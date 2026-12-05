use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Match   qw(is_matching);
use Local::Mock    qw(stub);
use Local::Options qw(with_options);
use Mock::Sentry::Transport::HTTP;
use Sentry::JSON qw(decode_json encode_json false true);
use Sentry::Logger;
use URI;
use POSIX ();
use Scalar::Util 'looks_like_number';
use Sentry::Client;
use Sentry::Stacktrace::Registry;
use Sentry::DataScrubber;
use Sentry::Scope;
use Sentry::Severity;
use Sentry::Tracing::Span;
use File::Spec ();

# Frames name files absolutely, also when perl got them relatively
my $ABS_FILE = File::Spec->rel2abs(__FILE__);

{

  package My::Error;
  use Sentry::Base -base;

  package My::Error::Sub;
  use Sentry::Base 'My::Error';

  package My::Chained;
  use Sentry::Base -base;
  has [qw(message cause)];

  package My::Integration::Active;
  use Sentry::Base 'Sentry::Integration::Base';
  sub install ($self) { $self->activate }

  package My::Integration::Idle;
  use Sentry::Base 'Sentry::Integration::Base';
  sub install ($self) { }

  # Notes in the event that it processed it, and with which client
  package My::Integration::Processing;
  use Sentry::Base 'Sentry::Integration::Base';
  has mark    => 'processing';
  has clients => sub { [] };
  sub install ($self) { }

  sub process_event ($self, $event, $hint, $client) {
    push $self->clients->@*,                $client;
    push $event->{extra}{processed_by}->@*, $self->mark;
    return $event;
  }

  # What the option integrations accepts: no Sentry::Integration::Base
  package My::Integration::Plain;
  sub new        ($class)         { bless {}, $class }
  sub setup_once ($self)          { }
  sub setup      ($self, $client) { }

  package My::Integration::Dropping;
  use Sentry::Base 'Sentry::Integration::Base';
  has failure => undef;
  sub install ($self) { }

  sub process_event ($self, $event, $hint, $client) {
    die $self->failure if defined $self->failure;
    return undef;
  }
}

sub sent_exceptions ($transport) {
  $transport->expect_to_have_sent_once;
  return decode_json(encode_json($transport->events_sent->[0]{exception}))
    ->{values};
}

# Exception values without their stack trace
sub sent_values ($transport) {
  return [map { delete $_->{stacktrace}; $_ } sent_exceptions($transport)->@*];
}

describe 'Sentry::Client' => sub {
  my $client;
  my $transport;

  before each => sub {
    $transport = Mock::Sentry::Transport::HTTP->new;
    $client    = Sentry::Client->new(transport => $transport);
  };

  describe 'event_from_message()' => sub {
    it 'sets the event_id' => sub {
      my $event = $client->event_from_message('hello', Sentry::Severity->Info,
        { event_id => 'abc' });

      is_deeply $event =>
        { level => 'info', event_id => 'abc', message => 'hello' };
    };

    it 'skips the event_id' => sub {
      my $event = $client->event_from_message('hello');

      is_deeply $event =>
        { level => 'info', event_id => undef, message => 'hello' };
    };
  };

  describe 'capture_message()' => sub {
    it 'message only' => sub {
      $client->capture_message('hello');

      is $transport->events_sent->@*, 1;

      my %event = $transport->events_sent->[0]->%*;
      ok defined $event{event_id};
      ok looks_like_number($event{timestamp});
      is $event{message} => 'hello';
    };

    it 'sends level info unless given' => sub {
      $client->capture_message('default');
      $client->capture_message('given', 'warning');

      is_deeply [map { $_->{level} } $transport->events_sent->@*],
        ['info', 'warning'];
    };

    it 'attaches the stack of the capturing code as current thread' => sub {
      $client = with_options($client, attach_stacktrace => 1);
      my $capture_line = __LINE__ + 1;
      $client->capture_message('hello');

      my $threads
        = decode_json(encode_json($transport->events_sent->[0]{threads}))
        ->{values};
      my $innermost = $threads->[0]{stacktrace}{frames}[-1];
      is_deeply [
        scalar $threads->@*,
        $threads->[0]->@{qw(crashed current)},
        $innermost->@{qw(abs_path lineno)},
        defined $innermost->{context_line}
        ],
        [1, false, true, $ABS_FILE, $capture_line, !!1];
    };

    # Messages are grouped by their text then; exceptions keep the stack of
    # the capturing code, which other languages' exceptions carry anyway
    it 'attaches no stack trace to messages by default' => sub {
      $client->capture_message('hello');
      $client->capture_exception(My::Chained->new(message => 'oops'));

      is_deeply [
        exists $transport->events_sent->[0]{threads},
        exists $transport->events_sent->[1]{exception}{values}[0]{stacktrace}
        ],
        [!!0, !!1];
    };

    # Like sentry-python, which leaves out None
    it 'sends no fields without a value' => sub {
      $client
        = with_options($client, traces_sample_rate => 1);    # trace of the span
      my $scope = Sentry::Scope->new(client => $client);
      my $span  = Sentry::Tracing::Span->new(op => 'task');
      $scope->set_span($span);
      $client->capture_message('hello', undef, undef, $scope);

      my $event = decode_json(encode_json($transport->events_sent->[0]));
      is_deeply [
        [sort keys $event->%*],
        [sort keys $event->{contexts}{trace}->%*],
        [sort keys $span->start_child({ op => 'db' })->TO_JSON->%*],
        ],
        [
          [qw(contexts environment event_id level message platform
            server_name timestamp)],
          [qw(op origin span_id trace_id)],
          [qw(op origin parent_span_id span_id start_timestamp trace_id)],
        ];
    };

    it 'attaches no stack trace to transactions' => sub {
      $client->capture_event({ type => 'transaction', transaction => '/' });

      ok !exists $transport->events_sent->[0]{threads};
    };

    it 'leaves the hint of the caller alone' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(
        sub ($event, $hint) {
          $hint->{added} = 1;
          return $event;
        }
      );
      my %hint = (event_id => 'abc');

      $client->capture_message('hello', undef, \%hint, $scope);

      is_deeply \%hint, { event_id => 'abc' };
    };

    it 'w/ scope' => sub {
      my %tags  = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => {%tags});
      $client->capture_message('foo', undef, undef, $scope);

      is $transport->events_sent->@*, 1, 'Event was sent';

      my %event = $transport->events_sent->[0]->%*;
      is_deeply $event{tags}, \%tags;
    };
  };

  describe 'capture_event()' => sub {
    it 'event only' => sub {
      my $event = { event => 'happened' };
      $client->capture_event($event);

      is $transport->events_sent->@*, 1;

      my %event = $transport->events_sent->[0]->%*;
      ok defined $event{event_id};
      ok looks_like_number($event{timestamp});
      is $event{event} => 'happened';
    };

    it 'w/ scope' => sub {
      my %tags  = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => {%tags});
      my $event = { event => 'happened' };
      $client->capture_event($event, undef, $scope);

      is $transport->events_sent->@*, 1, 'Event was sent';

      my %event = $transport->events_sent->[0]->%*;
      is_deeply $event{tags}, \%tags;
    };

    it 'updates scope' => sub {
      my %tags  = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => {%tags});
      my $event = { event => 'happened' };
      $client->capture_event($event,
        { capture_context => { tags => { foo => 'baz' } } }, $scope);

      is $transport->events_sent->@*, 1, 'Event was sent';

      my %event = $transport->events_sent->[0]->%*;
      is_deeply $event{tags}, { %tags, foo => 'baz' };
    };
  };

  describe 'capture_exception()' => sub {
    it 'captures a string' => sub {
      $client->capture_exception("boom\n");

      is_deeply sent_values($transport),
        [{
          type      => 'Error',
          value     => 'boom',
          mechanism => { type => 'generic', handled => true },
        }];
    };

    it 'captures an exception object' => sub {
      $client->capture_exception(My::Chained->new(message => 'oops'));

      is_deeply sent_values($transport),
        [{
          type      => 'My::Chained',
          module    => 'My::Chained',
          value     => 'oops',
          mechanism => { type => 'generic', handled => true },
        }];
    };

    it 'takes the mechanism from the hint' => sub {
      $client->capture_exception("boom\n",
        { mechanism => { type => 'mojolicious', handled => 0 } });

      is_deeply sent_values($transport)->[0]{mechanism},
        { type => 'mojolicious', handled => false };
    };

    it 'captures causes as linked exceptions, oldest first' => sub {
      my $exception = My::Chained->new(
        message => 'top',
        cause   => My::Chained->new(message => 'root')
      );
      $client->capture_exception($exception,
        { mechanism => { type => 'cgi', handled => 0 } });

      is_deeply sent_values($transport),
        [
          {
            type      => 'My::Chained',
            module    => 'My::Chained',
            value     => 'root',
            mechanism => {
              type         => 'chained',
              handled      => false,
              source       => 'cause',
              exception_id => 1,
              parent_id    => 0,
            },
          },
          {
            type      => 'My::Chained',
            module    => 'My::Chained',
            value     => 'top',
            mechanism => { type => 'cgi', handled => false, exception_id => 0 },
          },
        ];
    };

    it 'reports the capture location of exceptions without stack trace' =>
      sub {
        my $capture_line = __LINE__ + 1;
        $client->capture_exception(My::Chained->new(message => 'oops'));
        my $innermost
        = sent_exceptions($transport)->[0]{stacktrace}{frames}[-1];

        is_deeply [$innermost->@{qw(abs_path lineno)}],
        [$ABS_FILE, $capture_line];
      };

    it 'sends no source context without include_source_context' => sub {
      $client = with_options($client, include_source_context => 0);
      $client->capture_exception("boom\n");

      my $innermost
        = sent_exceptions($transport)->[0]{stacktrace}{frames}[-1];
      is_deeply [$innermost->{abs_path}, exists $innermost->{context_line}],
        [$ABS_FILE, ''];
    };

    it 'sends no stack trace for causes without one' => sub {
      $client->capture_exception(My::Chained->new(
        message => 'top',
        cause   => My::Chained->new(message => 'root')
      ));

      is_deeply [map { exists $_->{stacktrace} }
          sent_exceptions($transport)->@*], [!!0, !!1];
    };

    it 'applies in_app_include and in_app_exclude' => sub {
      $client = with_options(
        $client,
        in_app_include => ['Local::Spec'],
        in_app_exclude => ['main']
      );
      $client->capture_exception("boom\n");
      my %in_app = map { ($_->{module} // 'script' => $_->{in_app}) }
        sent_exceptions($transport)->[0]{stacktrace}{frames}->@*;

      is_deeply [@in_app{qw(script Local::Spec)}], [false, true];
    };

    it 'locates application files by the project root' => sub {
      $client = with_options($client, project_root => '/srv/app');
      my %options = $client->stacktrace_options;

      is $options{origin}->project_root, '/srv/app';
    };

    it 'captures an unblessed reference' => sub {
      $client->capture_exception(
        { code => 42, deep => { a => { b => { c => 1 } } } });

      is_deeply sent_values($transport),
        [{
          type  => 'HASH',
          value => qq[{\n  "code" => 42,\n  "deep" => {\n    "a" => {\n]
          . qq[      "b" => "HASH(...)"\n    }\n  }\n}\n],
          mechanism => { type => 'generic', handled => true },
        }];
    };

    it 'captures a blessed object without message' => sub {
      my $exception = bless {}, 'My::Exception';
      $client->capture_exception($exception);

      is_deeply [sent_values($transport)->[0]->@{qw(type value)}],
        ['My::Exception', "$exception"];
    };
  };

  describe 'before_send' => sub {
    it 'before_send alters the event object' => sub {
      $client = with_options(
        $client,
        before_send => sub ($event, $hint) {
          $event->{dist} = 'abc';
          return $event;
        }
      );

      $client->capture_message('katze');
      $transport->expect_to_have_sent_once;
      $transport->expect_to_have_sent_data(dist => 'abc');
    };

    it 'discards the event without error and returns undef' => sub {
      $client = with_options(
        $client,
        before_send => sub ($event, $hint) {
          return undef;
        }
      );

      my $event_id;
      my $stderr
        = stderr_of { $event_id = $client->capture_message('katze') };
      is_deeply [$event_id, $transport->events_sent, $stderr],
        [undef, [], ''];
    };

    it 'gets the original exception in the hint' => sub {
      my $hint;
      $client = with_options(
        $client,
        before_send => sub ($event, $given_hint) {
          $hint = $given_hint;
          return $event;
        }
      );
      my $exception = My::Error->new;

      $client->capture_exception($exception, { capture_context => undef });

      is_deeply $hint,
        {
          original_exception => $exception,
          capture_context    => undef,
          attachments        => [],
        };
    };

    # Objects of the SDK would show other fields (line) and no source
    it 'and event processors get the stack traces as they are sent' => sub {
      my %seen;
      my $record = sub ($by, $event) {
        push $seen{$by}->@*, map {
          my $stacktrace = $_->{stacktrace};
          [ref $stacktrace, ref $stacktrace->{frames}[0]]
        } map { (($event->{$_} // {})->{values} // [])->@* }
          qw(exception threads);
        $seen{last} = $event;
        return $event;
      };
      $client = with_options(
        $client,
        attach_stacktrace => 1,
        before_send => sub ($event, $) { $record->(before_send => $event) }
      );
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(
        sub ($event, $) {
          $record->(processor => $event);
        }
      );

      $client->capture_exception(My::Error->new, undef, $scope);
      $client->capture_message('stack', undef, undef, $scope);
      my @sent
        = map { decode_json(encode_json($_)) } $transport->events_sent->@*;
      my $frame = $sent[0]{exception}{values}[0]{stacktrace}{frames}[-1];

      # JSON booleans of the decoded event equal perl's of the hook's
      is_matching [
        $seen{processor},     $seen{before_send},
        $seen{last}{threads}, [sort grep { $_ ne 'vars' } keys $frame->%*]
        ],
        [
          [[HASH => 'HASH'], [HASH => 'HASH']],
          [[HASH => 'HASH'], [HASH => 'HASH']],
          $sent[1]{threads},
          [qw(abs_path context_line filename function in_app lineno
            post_context pre_context)]
        ];
    };

    it 'is not called for transactions with before_send_transaction' => sub {
      $client = with_options(
        $client,
        before_send             => sub { die 'must not be called' },
        before_send_transaction => sub ($event, $) {$event}
      );

      $client->capture_event({ type => 'transaction', transaction => 'tx' });

      $transport->expect_to_have_sent_once;
    };

    # Deprecated, as in 1.x
    it 'gets transactions without before_send_transaction' => sub {
      my @seen;
      $client = with_options(
        $client,
        before_send => sub ($event, $) {
          push @seen, $event->{transaction};
          return $event->{transaction} eq 'drop' ? undef : $event;
        }
      );

      $client->capture_event({ type => 'transaction', transaction => $_ })
        for qw(keep drop);

      is_deeply [\@seen,
        [map { $_->{transaction} } $transport->events_sent->@*]],
        [[qw(keep drop)], ['keep']];
    };
  };

  # Like sentry-python's EventScrubber: the data the application sets
  describe 'scrubbing' => sub {
    my $sent = sub ($event, %options) {
      my $seen;
      my $keep = sub ($event, $) { $seen = $event };
      $client = with_options(
        $client, %options,
        before_send             => $keep,
        before_send_transaction => $keep
      );
      $client->capture_event($event);
      return $seen;
    };
    my %data = (
      password   => 'hunter2',
      nested     => { api_key => 'abc', list => [{ token => 'x' }], n => 1 },
      ip_address => '192.0.2.1',
    );
    my %scrubbed = (
      password => '[Filtered]',
      nested   => {
        api_key => '[Filtered]',
        list    => [{ token => '[Filtered]' }],
        n       => 1
      },
      ip_address => '[Filtered]',
    );

    it 'filters credentials and personal data before before_send' => sub {
      my $event = $sent->({
        message     => 'scrubbed',
        extra       => {%data},
        user        => { id    => 1, %data },
        contexts    => { app   => { secret => 's' } },
        tags        => { token => 't' },
        breadcrumbs => [{ message => 'b', data => {%data} }],
        request     => {
          url          => 'https://example.com/?token=abc#t',
          query_string => 'a=1&password=x',
          headers      =>
            { Authorization => 'Basic x', 'X-Real-IP' => '192.0.2.1' },
          cookies => { sessionid => 'abc' },
          data    => {%data},
          env     => { SERVER_NAME => 'example.com', SECRET_KEY => 's' },
        },
      });

      is_deeply [@$event{qw(extra user contexts tags breadcrumbs request)}],
        [
          {%scrubbed},
          { id => 1, %scrubbed },
          {
            app     => { secret => 's' },
            runtime => $event->{contexts}{runtime},
            os      => $event->{contexts}{os}
          },
          { token => 't' },
          [{ message => 'b', data => {%scrubbed} }],
          {
            url          => 'https://example.com/?token=[Filtered]',
            query_string => 'a=1&password=[Filtered]',
            headers      =>
            { Authorization => '[Filtered]', 'X-Real-IP' => '[Filtered]' },
            data => {%scrubbed},
            env  => { SERVER_NAME => 'example.com' },
          },
        ];
    };

    it 'scrubs credentials in messages and breadcrumb messages' => sub {
      my $event = $sent->({
        logentry => {
          message   => 'Fetching %s failed',
          params    => ['password', 'https://jane:pw@example.com/'],
          formatted => 'Fetching https://jane:pw@example.com/ failed',
        },
        breadcrumbs =>
          [{ message => 'Sent Bearer abc123', data => { a => 1 } }],
      });

      is_deeply [$event->{logentry}, $event->{breadcrumbs}],
        [
          {
            message   => 'Fetching %s failed',
            params    => ['password', 'https://example.com/'],
            formatted => 'Fetching https://example.com/ failed',
          },
          [{ message => 'Sent Bearer [Filtered]', data => { a => 1 } }],
        ];
    };

    it 'filters headers in any data like those of the request' => sub {
      my %headers = (
        cookie => 'sessionid=abc',
        env    => {
          HTTP_COOKIE          => 'a=1',
          HTTP_X_FORWARDED_FOR => '192.0.2.1',
          HTTP_REFERER         => 'https://example.com/?token=abc',
        },
        'X-Forwarded-Email' => 'jane@example.com',
      );
      my $event = $sent->({
        message     => 'scrubbed',
        extra       => {%headers},
        breadcrumbs => [{ data => { set_cookie => 'id=1' } }],
      });

      is_deeply [$event->{extra}, $event->{breadcrumbs}[0]{data}],
        [
          {
            cookie => '[Filtered]',
            env    => {
              HTTP_COOKIE          => '[Filtered]',
              HTTP_X_FORWARDED_FOR => '[Filtered]',
              HTTP_REFERER         => 'https://example.com/?token=[Filtered]',
            },
            'X-Forwarded-Email' => '[Filtered]',
          },
          { set_cookie => '[Filtered]' }
        ];
    };

    # Forms of Sentry's protocol
    it 'filters headers and query strings given as pairs' => sub {
      my $event = $sent->({
        message => 'scrubbed',
        request => {
          headers      => [['Authorization', 'Basic x'], ['Accept', '*/*']],
          query_string => [['token',         'abc'],     ['a',      '1']],
        },
      });

      is_deeply $event->{request},
        {
          headers      => [['Authorization', '[Filtered]'], ['Accept', '*/*']],
          query_string => [['token',         '[Filtered]'], ['a',      '1']],
        };
    };

    it 'filters the variables of stack trace frames' => sub {
      my $frames = sub (%vars) {
        { frames => [{ function => 'run', vars => {%vars} }] };
      };
      my $event = $sent->({
        exception => {
          values => [{
            type       => 'Error',
            stacktrace => $frames->('$token' => 't', '%headers' => {%data})
          }]
        },
        threads => {
          values =>
            [{ stacktrace => $frames->('$password' => 'p', '$a' => 1) }]
        },
      });

      is_deeply [
        $event->{exception}{values}[0]{stacktrace},
        $event->{threads}{values}[0]{stacktrace}
        ],
        [
          $frames->('$token'    => '[Filtered]', '%headers' => {%scrubbed}),
          $frames->('$password' => '[Filtered]', '$a'       => 1),
        ];
    };

    it 'keeps personal data with send_default_pii' => sub {
      my $event = $sent->(
        {
          message => 'scrubbed',
          user    => { ip_address => '192.0.2.1', password => 'p' }
        },
        send_default_pii => 1
      );

      is_deeply $event->{user},
        { ip_address => '192.0.2.1', password => '[Filtered]' };
    };

    it 'filters the pii_denylist only without send_default_pii' => sub {
      my @extras = map {
        $sent->(
          {
            message => 'scrubbed',
            extra   => { birth_date => 'b', city => 'c' }
          },
          pii_denylist     => ['birth_date'],
          send_default_pii => $_
        )->{extra}
      } 0, 1;

      is_deeply \@extras,
        [
          { birth_date => '[Filtered]', city => 'c' },
          { birth_date => 'b',          city => 'c' }
        ];
    };

    it 'scrubs with the event_scrubber given instead' => sub {
      my $scrubber = Sentry::DataScrubber->new(denylist => ['customer']);
      my $event    = $sent->(
        { message => 'scrubbed', extra => { customer => 'c', %data } },
        event_scrubber => $scrubber
      );

      is_deeply $event->{extra}, { %scrubbed, customer => '[Filtered]' };
    };

    it 'scrubs nothing with a false event_scrubber' => sub {
      my $event = $sent->(
        { message => 'scrubbed', extra => {%data}, user => {%data} },
        event_scrubber => 0
      );

      is_deeply [$event->{extra}, $event->{user}], [{%data}, {%data}];
    };

    it 'filters the data of spans' => sub {
      my $event = $sent->({
        type        => 'transaction',
        transaction => 'tx',
        spans => [{ op => 'db', data => { %data, 'db.system.name' => 'x' } }],
        contexts => { trace => { op => 'http', data => {%data} } },
      });

      is_deeply [$event->{spans}[0]{data}, $event->{contexts}{trace}],
        [
          { %scrubbed, 'db.system.name' => 'x' },
          { op => 'http', data => {%scrubbed} }
        ];
    };
  };

  describe 'before_send_transaction' => sub {
    before each => sub {
      $client = with_options(
        $client,
        before_send_transaction => sub ($event, $hint) {
          return undef if $event->{transaction} eq 'drop';
          $event->{tags}{seen} = 1;
          return $event;
        }
      );
    };

    it 'alters and drops transactions' => sub {
      my @event_ids = map {
        $client->capture_event({ type => 'transaction', transaction => $_ })
      } qw(keep drop);

      is_deeply [
        defined $event_ids[0],
        $event_ids[1],
        $transport->events_sent->[0]{tags},
        scalar $transport->events_sent->@*
        ],
        [!!1, undef, { seen => 1 }, 1];
    };

    it 'is not called for errors' => sub {
      $client->capture_message('drop');

      is_deeply [
        scalar $transport->events_sent->@*,
        $transport->events_sent->[0]{tags}
        ],
        [1, undef];
    };
  };

  describe 'ignore_errors' => sub {
    before each => sub {
      $client = with_options($client,
        ignore_errors => ['My::Error', 'HASH', qr/^ignore me/]);
    };

    it 'drops exceptions of the given classes and their subclasses' => sub {
      is_deeply [
        $client->capture_exception(My::Error->new),
        $client->capture_exception(My::Error::Sub->new),
        $client->capture_exception({ code => 42 }),
        $transport->events_sent
        ],
        [undef, undef, undef, []];
    };

    it 'drops exceptions whose message matches a regex' => sub {
      is_deeply [$client->capture_exception("ignore me\n"),
        $transport->events_sent],
        [undef, []];
    };

    # As before values lost the place perl appends
    it 'matches regexes against the message with its place, too' => sub {
      $client
        = with_options($client, ignore_errors => [qr{ at /x/My/Db\.pm line}]);
      is_deeply [
        $client->capture_exception("timeout at /x/My/Db.pm line 3.\n"),
        $transport->events_sent
        ],
        [undef, []];
    };

    it 'sends other exceptions and messages' => sub {
      $client->capture_exception("keep me\n");
      $client->capture_message('ignore me');

      is scalar $transport->events_sent->@*, 2;
    };

    it 'tests the captured exception, not its cause' => sub {
      $client->capture_exception(
        My::Chained->new(message => 'keep me', cause => "ignore me\n"));
      $client->capture_event({
        exception => {
          values => [
            { type => 'My::Error', value => 'cause' },
            { type => 'Other',     value => 'keep me' }
          ]
        }
      });

      is scalar $transport->events_sent->@*, 2;
    };

    # As the event reports it, e.g. a string Mojolicious wrapped
    it 'tests the string a die handler wrapped, not the wrapper' => sub {
      $client = with_options($client, ignore_errors => ['Error']);
      my $wrapper = My::Error->new;
      Sentry::Stacktrace::Registry->record_wrapping($wrapper, "boom\n");
      is_deeply [$client->capture_exception($wrapper),
        $transport->events_sent],
        [undef, []];
    };

    # E.g. DBIx::Class::Exception[40001]: the class and the DBI error
    it 'drops objects by the type an integration found out' => sub {
      $client = with_options($client, ignore_errors => ['My::Error[40001]']);
      my ($deadlock, $other) = (My::Error->new, My::Error->new);
      Sentry::Stacktrace::Registry->record_type($deadlock,
        'My::Error[40001]');
      $client->capture_exception($_) for $deadlock, $other;

      is_deeply [map { $_->{exception}{values}[-1]{type} }
          $transport->events_sent->@*], ['My::Error'];
    };

    it 'does not take objects for their reference type' => sub {
      $client->capture_exception(My::Chained->new(message => 'hash based'));

      is scalar $transport->events_sent->@*, 1;
    };
  };

  describe 'ignore_transactions' => sub {
    it 'drops transactions with a matching name' => sub {
      $client = with_options($client, ignore_transactions => [qr{/health\z}]);

      $client->capture_event({ type => 'transaction', transaction => $_ })
        for 'GET /health', 'GET /users';

      is_deeply [map { $_->{transaction} } $transport->events_sent->@*],
        ['GET /users'];
    };
  };

  describe 'sample_rate' => sub {
    it 'drops errors but not transactions' => sub {
      $client = with_options($client, sample_rate => 0);

      is_deeply [
        $client->capture_message('dropped'),
        $client->capture_exception('dropped'),
        $client->capture_event({ type => 'transaction', transaction => 'tx' })
        ? 1
        : 0,
        ],
        [undef, undef, 1];
    };
  };

  describe 'event processors' => sub {
    it 'drops the event if a processor returns undef' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub {undef});
      $scope->add_event_processor(sub { die 'must not be called' });

      is_deeply [
        $client->capture_message('foo', undef, undef, $scope),
        $transport->events_sent
        ],
        [undef, []];
    };
  };

  describe 'process_event of its integrations' => sub {
    my $processing = sub (@marks) {
      return map { My::Integration::Processing->new(mark => $_) } @marks;
    };
    my $client_with = sub (@integrations) {
      return Sentry::Client->new(
        transport => $transport,
        _options  =>
          { default_integrations => 0, integrations => [@integrations] }
      );
    };
    my $processed_by = sub () {
      return [map { $_->{extra}{processed_by} } $transport->events_sent->@*];
    };

    after each => sub {
      splice Sentry::Scope::get_global_event_processors()->@*, 0;
    };

    it 'runs after the error processors, before the global and scope ones' =>
      sub {
        my $scope = Sentry::Scope->new;
        my $mark  = sub ($name) {
          return sub ($event, $) {
            push $event->{extra}{processed_by}->@*, $name;
            return $event;
          };
        };
        $scope->add_event_processor($mark->('scope'));
        $scope->add_error_processor($mark->('error'));
        Sentry::Scope::add_global_event_processor($mark->('global'));

        $client_with->($processing->(qw(first second)))
        ->capture_exception("failed\n", undef, $scope);

        is_deeply $processed_by->(), [[qw(error first second global scope)]];
      };

    it 'gets the client; other clients do not apply it' => sub {
      my ($integration) = $processing->('integration');
      my $client        = $client_with->($integration);
      my $other         = $client_with->();
      $_->capture_message('hello', undef, undef, Sentry::Scope->new)
        for $client, $other;

      is_deeply [$processed_by->(), $integration->clients],
        [[['integration'], undef], [$client]];
    };

    it 'skips integrations without it' => sub {
      my $event_id;
      my $stderr = stderr_of {
        $event_id = $client_with->(
          My::Integration::Plain->new,
          $processing->('integration')
        )->capture_message('hello');
      };

      is_deeply [defined $event_id, $stderr, $processed_by->()],
        [!!1, '', [['integration']]];
    };

    it 'runs for events captured without a scope' => sub {
      $client_with->($processing->('integration'))->capture_message('hello');

      is_deeply $processed_by->(), [['integration']];
    };

    it 'drops the event if it returns undef, counted as by an event processor'
      => sub {
        my ($after) = $processing->('after');
        my $event_id = $client_with->(My::Integration::Dropping->new, $after)
        ->capture_message('hello');

        is_deeply [
          $event_id,       $transport->events_sent,
          $after->clients, $transport->discarded_events
        ],
        [
          undef,
          [],
          [],
          [{ reason => 'event_processor', category => 'error', quantity => 1 }]
        ];
      };

  };

  # Like sentry-python's capture_internal_exceptions: a broken processor
  # costs its changes, not the event. Nothing is dropped, so nothing counts
  # in client reports.
  describe 'a processor that dies' => sub {
    my $event = {
      event_id  => 'a' x 32,
      timestamp => 1,
      message   => 'hello',
      level     => 'error',
      contexts  => { trace => { trace_id => 'b' x 32, span_id => 'c' x 16 } },
    };

    # The event sent and the debug log, with $setup (given the scope) in
    # effect
    my $sent_with = sub ($client, $setup = sub ($) { }) {
      my $scope  = Sentry::Scope->new;
      my $logger = Sentry::Logger::logger;
      my $active = $logger->active_contexts;
      my $before = $transport->events_sent->@*;
      $setup->($scope);
      $logger->set_debug(1);
      my $stderr = stderr_of {
        $client->capture_event({ $event->%* }, undef, $scope);
      };
      $logger->active_contexts($active);
      splice Sentry::Scope::get_global_event_processors()->@*, 0;
      return [
        [
          $transport->events_sent->@[
            $before .. $#{ $transport->events_sent }
          ]
        ],
        [grep {/failed/} split /\n/, $stderr],
        $transport->discarded_events
      ];
    };
    my $plain = sub () {
      return Sentry::Client->new(
        transport => $transport,
        _options  => { default_integrations => 0 }
      );
    };

    it 'is an integration: the event goes on as it was' => sub {
      my $failing = Sentry::Client->new(
        transport => $transport,
        _options  => {
          default_integrations => 0,
          integrations         =>
            [My::Integration::Dropping->new(failure => "broken\n")]
        }
      );
      my ($expected) = $sent_with->($plain->())->@*;

      is_deeply $sent_with->($failing),
        [
          $expected,
          [
              '[Sentry] My::Integration::Dropping failed to process the event,'
            . ' keeping it as it was: broken'
          ],
          []
        ];
    };

    it 'is a global event processor: the event goes on as it was' => sub {
      my ($expected) = $sent_with->($plain->())->@*;

      is_deeply $sent_with->(
        $plain->(),
        sub ($) {
          Sentry::Scope::add_global_event_processor(sub { die "broken\n" });
        }
        ),
        [
          $expected,
          [
              '[Sentry] An event processor failed, keeping the event as it was:'
            . ' broken'
          ],
          []
        ];
    };

    it 'is an event processor of a scope: the event goes on as it was' =>
      sub {
        my ($expected) = $sent_with->($plain->())->@*;

        is_deeply $sent_with->(
          $plain->(),
          sub ($scope) {
            $scope->add_event_processor(sub { die "broken\n" });
          }
        ),
        [
          $expected,
          [
              '[Sentry] An event processor failed, keeping the event as it was:'
            . ' broken'
          ],
          []
        ];
      };
  };

  describe 'failures' => sub {
    it 'of callbacks are logged with their name and drop the event' => sub {
      $client = with_options($client, before_send => sub { die "broken\n" });

      my $event_id;
      my $stderr = stderr_of { $event_id = $client->capture_message('x') };

      is_deeply [$event_id, $stderr, $transport->events_sent],
        [
          undef,
          "[Sentry] ERROR: before_send failed, dropping the event: broken\n", []
        ];
    };

    it 'of the SDK are logged and return undef' => sub {
      stub('Sentry::Client', '_prepare_event', sub { die "sdk broken\n" });

      my $event_id;
      my $stderr = stderr_of { $event_id = $client->capture_message('x') };

      is_deeply [$event_id, $stderr],
        [undef, "[Sentry] ERROR: Capturing the event failed: sdk broken\n"];
    };
  };

  describe 'client reports' => sub {
    my $discarded = sub ($reason, $category, $quantity = 1) {
      return {
        reason   => $reason,
        category => $category,
        quantity => $quantity
      };
    };
    my $transaction = sub ($name = 'tx', $spans = 2) {
      return {
        type        => 'transaction',
        transaction => $name,
        spans       => [map { { span_id => $_ } } 1 .. $spans]
      };
    };

    it 'count events dropped by sampling and ignore options' => sub {
      $client = with_options($client, sample_rate         => 0);
      $client = with_options($client, ignore_transactions => [qr/health/]);
      $client->capture_message('sampled out');
      $client->capture_event($transaction->('/health'));
      $client = with_options($client, sample_rate   => 1);
      $client = with_options($client, ignore_errors => [qr/ignored/]);
      $client->capture_exception("ignored\n");

      is_deeply $transport->discarded_events,
        [
          $discarded->(event_processor => 'error'),
          $discarded->(event_processor => 'span', 3),
          $discarded->(event_processor => 'transaction'),
          $discarded->(sample_rate     => 'error'),
        ];
    };

    it 'count events dropped by event processors and callbacks' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub {undef});
      $client->capture_message('processed', undef, undef, $scope);
      $client = with_options($client, before_send => sub {undef});
      $client->capture_message('dropped');
      $client = with_options($client, before_send_transaction => sub {undef});
      $client->capture_event($transaction->());

      is_deeply $transport->discarded_events,
        [
          $discarded->(before_send     => 'error'),
          $discarded->(before_send     => 'span', 3),
          $discarded->(before_send     => 'transaction'),
          $discarded->(event_processor => 'error'),
        ];
    };

    it 'count spans removed by before_send_transaction' => sub {
      $client = with_options(
        $client,
        before_send_transaction => sub ($event, $) {
          shift $event->{spans}->@*;
          return $event;
        }
      );
      $client->capture_event($transaction->('tx', 3));

      is_deeply [scalar $transport->events_sent->@*,
        $transport->discarded_events],
        [1, [$discarded->(before_send => 'span', 1)]];
    };

    it 'count failures of callbacks and of the SDK' => sub {
      $client = with_options($client, before_send => sub { die "broken\n" });
      stderr_of { $client->capture_message('x') };
      stub('Sentry::Client', '_prepare_event', sub { die "sdk broken\n" });
      stderr_of { $client->capture_event($transaction->('tx', 0)) };

      is_deeply $transport->discarded_events,
        [
          $discarded->(callback_error     => 'error'),
          $discarded->(internal_sdk_error => 'span'),
          $discarded->(internal_sdk_error => 'transaction'),
        ];
    };
  };

  describe 'default data' => sub {
    it 'adds server_name and the runtime and os contexts' => sub {
      $client = with_options($client, server_name => 'web1');
      my ($os_name, undef, $os_version) = POSIX::uname();

      $client->capture_message('hello');

      my $event = $transport->events_sent->[0];
      is_deeply [$event->@{qw(server_name contexts)}],
        [
          'web1',
          {
            runtime => { name => 'perl',   version => sprintf('%vd', $^V) },
            os      => { name => $os_name, version => $os_version },
          }
        ];
    };

    it 'keeps contexts of the event' => sub {
      $client->capture_event({
        contexts => { runtime => { name => 'mine' } } });

      is_deeply $transport->events_sent->[0]{contexts}{runtime},
        { name => 'mine' };
    };

    it 'links errors without span by the trace of the scope' => sub {
      my $scope = Sentry::Scope->new;
      $client->capture_message('one', undef, undef, $scope);
      $client->capture_message('two', undef, undef, $scope);

      is_deeply [map { $_->{contexts}{trace} } $transport->events_sent->@*],
        [($scope->propagation_context->get_trace_context) x 2];
    };
  };

  describe 'normalization' => sub {
    it 'makes data of the application serializable' => sub {
      $client = with_options($client, normalize_depth => 2);
      my $object = My::Error->new;
      my %extra  = (object => $object, deep => { a => { b => 1 } });
      $extra{node}{self} = $extra{node} = {};
      my $scope = Sentry::Scope->new(extra => \%extra);
      $scope->add_breadcrumb({
        message => 'crumb', data => { object => $object } });

      $client->capture_message('foo', undef, undef, $scope);

      my $event = $transport->events_sent->[0];
      is_deeply [$event->{extra}, $event->{breadcrumbs}[0]{data}],
        [
          {
            object => "$object",
            deep   => { a    => '[Object]' },
            node   => { self => '[Circular ~]' }
          },
          { object => "$object" }
        ];
    };

    # Shared references expand: 1000 references to one list of 1000
    # references to one list... would take ages and memory
    it 'limits the values of an event, not only depth and breadth' => sub {
      my $shared = 'x';
      $shared = [($shared) x 1000] for 1 .. 4;
      my $count;
      $count = sub ($data) {
        return 1 if ref $data ne 'ARRAY' && ref $data ne 'HASH';
        my @values = ref $data eq 'ARRAY' ? $data->@* : values $data->%*;
        my $sum    = 1;
        $sum += $count->($_) for @values;
        return $sum;
      };

      local $SIG{ALRM} = sub { die "timeout\n" };
      alarm 10;
      $client->capture_event({
        message => 'big', extra => { a => $shared, b => $shared } });
      alarm 0;
      my $event = $transport->events_sent->[0];

      # Beyond the budget, each level still has its items
      is_deeply [
        $count->($event->{extra}) <= 100_000 + 4 * 1000,
        $event->{extra}{a}[0][0][0][0],
        $event->{extra}{b},
        ],
        [!!1, 'x', '[Array]'];
    };

    it 'cuts strings of breadcrumbs, spans and request data' => sub {
      $client = with_options($client, max_value_length => 5);
      my $span  = Sentry::Tracing::Span->new(description => 'SELECT 1, 2');
      my $scope = Sentry::Scope->new;
      $scope->add_breadcrumb({
        message => 'SELECT 1', data => { x => 'yyyyyy' } });

      $client->capture_event(
        {
          request => { headers => { Referer => 'https://example.com' } },
          spans   => [$span],
        },
        undef, $scope
      );

      my $event = $transport->events_sent->[0];
      is_deeply [
        $event->{request},
        $event->{breadcrumbs}[0]->@{qw(message data)},
        $event->{spans}[0]{description}
        ],
        [
          { headers => { Referer => 'ht...' } }, 'SE...',
          { x       => 'yy...' },                'SE...'
        ];
    };

    it 'turns tags into strings of at most 200 characters' => sub {
      my $flag  = 1;
      my $scope = Sentry::Scope->new(
        tags => {
          count   => 3,
          flag    => \$flag,
          bool    => false,
          url     => URI->new('https://example.com'),
          long    => 'x' x 201,
          missing => undef,
          name    => 'jane',
        }
      );

      $client->capture_message('foo', undef, undef, $scope);

      # JSON shows strings and numbers apart
      is encode_json($transport->events_sent->[0]{tags}),
        encode_json({
          count => '3',
          flag  => 'true',
          bool  => 'false',
          url   => 'https://example.com',
          long  => 'x' x 197 . '...',
          name  => 'jane',
        });
    };

    it 'turns tags set by before_send into strings' => sub {
      $client = with_options(
        $client,
        before_send => sub ($event, $hint) {
          $event->{tags} = { count => 3 };
          return $event;
        }
      );

      $client->capture_message('foo');

      is encode_json($transport->events_sent->[0]{tags}),
        encode_json({ count => '3' });
    };

    it 'turns the tags of spans into strings like those of events' => sub {
      my $span = Sentry::Tracing::Span->new(
        tags => { count => 3, flag => \1, long => 'x' x 201, gone => undef });
      $span->set_tag(bool => false);
      $span->finish;

      $client->capture_event({
        type     => 'transaction',
        spans    => [$span],
        contexts => { trace => { tags => { status => 200 } } },
      });

      my $sent = $transport->events_sent->[0];
      is encode_json([$sent->{spans}[0]{tags}, $sent->{contexts}{trace}{tags}
        ]),
        encode_json([
          {
            count => '3',
            flag  => 'true',
            bool  => 'false',
            long  => 'x' x 197 . '...'
          },
          { status => '200' }
        ]);
    };

    it 'truncates exception values' => sub {
      $client = with_options($client, max_value_length => 5);
      my $event
        = { exception => { values => [{ type => 'X', value => 'too long' }] } };

      $client->capture_event($event);

      is_deeply [$transport->events_sent->[0]{exception},
        $event->{exception}],
        [
          { values => [{ type => 'X', value => 'to...' }] },
          { values => [{ type => 'X', value => 'too long' }] }
        ];
    };
  };

  # Like the official SDKs: not those whose module the application never
  # loaded
  # Lookups by class and the integrations processing events are derived
  # from them once
  it 'keeps its integrations: they cannot be replaced' => sub {
    my $integration = My::Integration::Idle->new;
    my $client      = Sentry::Client->new(
      transport => $transport,
      _options  =>
        { default_integrations => 0, integrations => [$integration] }
    );
    my $replaced
      = eval { $client->integrations([My::Integration::Active->new]); 1 };

    is_deeply [
      $replaced, $client->integrations,
      $client->get_integration('My::Integration::Active')
      ],
      [undef, [$integration], undef];
  };

  it 'lists the active integrations in a copy of the sdk metadata' => sub {
    my $client = Sentry::Client->new(
      transport => $transport,
      _options  => {
        _metadata            => { sdk => { name => 'sentry.perl' } },
        default_integrations => 0,
        integrations         =>
          [My::Integration::Active->new, My::Integration::Idle->new],
      },
    );
    $client->setup_integrations;

    $client->capture_message('hello');

    is_deeply [
      $transport->events_sent->[0]{sdk},
      $client->get_options->{_metadata}{sdk}
      ],
      [
        { name => 'sentry.perl', integrations => ['My::Integration::Active'], },
        { name => 'sentry.perl' }
      ];
  };

  # The options are read-only and shared by all events
  it 'lets before_send change the sdk metadata of its event only' => sub {
    my $client = Sentry::Client->new(
      transport => $transport,
      _options  => {
        _metadata => {
          sdk => { name => 'sentry.perl', packages => [{ name => 'cpan:A' }] }
        },
        default_integrations => 0,
        before_send          => sub ($event, $) {
          push $event->{sdk}{packages}->@*, { name => 'cpan:B' };
          $event->{sdk}{packages}[0]{version} = '1';
          return $event;
        },
      },
    );

    $client->capture_message('hello');

    is_deeply [
      $transport->events_sent->[0]{sdk},
      $client->get_options->{_metadata}{sdk}
      ],
      [
        {
          name     => 'sentry.perl',
          packages =>
          [{ name => 'cpan:A', version => '1' }, { name => 'cpan:B' }]
        },
        { name => 'sentry.perl', packages => [{ name => 'cpan:A' }] },
      ];
  };

  it 'returns the event id of sent events' => sub {
    my $event_id = $client->capture_message('hello');

    is $event_id, $transport->events_sent->[0]{event_id};
  };

  # Which hosts are private: see t/dsn.t
  it 'warns about DSNs without encryption, except for private networks' =>
    sub {
      my @dsns = qw(http://k@sentry.example.com/1 https://k@sentry.example.com/1
      http://k@10.1.2.3/1);
      my @warned = map {
        my $dsn = $_;
        Sentry::Logger::logger()->_last_reported({});
        my $stderr
        = stderr_of { Sentry::Client->new(_options => { dsn => $dsn }) };
        !!($stderr =~ /unencrypted/);
      } @dsns;

      is_deeply \@warned, [!!1, !!0, !!0];
    };

  describe 'flush()' => sub {
    it 'waits for the transport' => sub {
      my $flushed = $client->flush(3);

      is_deeply [$flushed, $transport->flushes], [1, [3]];
    };
  };

  describe 'close()' => sub {
    it 'flushes and stops capturing' => sub {
      my $flushed  = $client->close(3);
      my $event_id = $client->capture_message('too late');

      is_deeply [$flushed, $transport->flushes, $event_id,
        $transport->events_sent],
        [1, [3], undef, []];
    };
  };
};

runtests;
