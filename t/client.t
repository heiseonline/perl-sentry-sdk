use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

use Fixture::Client ();
use Local::Capture qw(stderr_of);
use Local::Match qw(is_matching);
use Local::Mock qw(stub);
use Local::Options qw(with_options);
use Mock::Sentry::Transport::HTTP;
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::Internal::Logger;
use URI;
use POSIX ();
use Scalar::Util 'looks_like_number';
use Sentry::Client;
use Sentry::Internal::Client::ExceptionEvent;
use Sentry::Transport::Memory;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::DataScrubber;
use Sentry::Scope;
use Sentry::Severity;
use Sentry::Tracing::Span;
use File::Spec ();
use Sentry::Internal::Process ();

# Frames name files absolutely, also when perl got them relatively
my $ABS_FILE = File::Spec->rel2abs(__FILE__);

# Where Fixture::Client captures
my $ABS_FIXTURE = File::Spec->rel2abs($INC{'Fixture/Client.pm'});

{
  package My::Error;
  use Sentry::Internal::Base -base;

  package My::Error::Sub;
  use Sentry::Internal::Base 'My::Error';

  package My::Chained;
  use Sentry::Internal::Base -base;
  has 'message';
  has cause => (is => 'rw');

  package My::Integration::Active;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub install($self) {
    $self->activate;
  }

  package My::Integration::Idle;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  sub install($self) {}

  # Notes in the event that it processed it, and with which client
  package My::Integration::Processing;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  has mark => (default => 'processing');
  has clients => (is => 'lazy', default => sub { [] });
  sub install($self) {}

  sub process_event($self, $event, $hint, $client) {
    push $self->clients->@*, $client;
    push $event->{extra}{processed_by}->@*, $self->mark;
    return $event;
  }

  # What the option integrations accepts: no Sentry::Integration::Base
  package My::Integration::Plain;
  sub new($class) {
    bless {}, $class;
  }
  sub setup_once($self) {}
  sub setup($self, $client) {}

  # A transport of an application: it implements send_envelope only
  package My::Transport::Minimal;
  use Sentry::Internal::Base 'Sentry::Transport';
  has envelopes => (is => 'lazy', default => sub { [] });

  sub send_envelope($self, $envelope) {
    push $self->envelopes->@*, $envelope;
    return;
  }

  # One that sends in its own time: it learns from sending_by how long
  # what the client hands over may take
  package My::Transport::Timed;
  use Sentry::Internal::Base 'My::Transport::Minimal';
  has sending_within => (is => 'lazy', default => sub { [] });

  sub sending_by($self, $timeout, $code) {
    push $self->sending_within->@*, $timeout;
    return $code->();
  }

  package My::Integration::Dropping;
  use Sentry::Internal::Base 'Sentry::Integration::Base';
  has 'failure';
  sub install($self) {}

  sub process_event($self, $event, $hint, $client) {
    die $self->failure if defined $self->failure;
    return undef;
  }
}

sub sent_exceptions($transport) {
  $transport->expect_to_have_sent_once;
  return decode_json(
    encode_json($transport->events_sent->[0]{exception}),
  )->{values};
}

# Exception values without their stack trace
sub sent_values($transport) {
  return [
    map {
      delete $_->{stacktrace};
      $_;
    } sent_exceptions($transport)->@*,
  ];
}

describe 'Sentry::Client' => sub {
  my $client;
  my $transport;

  before each => sub {
    $transport = Mock::Sentry::Transport::HTTP->new;
    $client = Sentry::Client->new(transport => $transport);
  };

  describe 'event_from_message()' => sub {
    it 'sets the event_id' => sub {
      my $event = Sentry::Internal::Client::Cores->of(
        $client,
      )->event_from_message('hello', Sentry::Severity::INFO, {
        event_id => 'abc',
      });

      is_deeply $event => {
        level => 'info',
        event_id => 'abc',
        message => 'hello',
      };
    };

    it 'skips the event_id' => sub {
      my $event = Sentry::Internal::Client::Cores->of(
        $client,
      )->event_from_message('hello');

      is_deeply $event => {
        level => 'info',
        event_id => undef,
        message => 'hello',
      };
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
      $client->capture_message('given', Sentry::Severity::WARNING);

      is_deeply [map { $_->{level} } $transport->events_sent->@*],
        ['info', 'warning'];
    };

    # https://develop.sentry.dev/sdk/telemetry/errors/#capturemessage
    it 'attaches the stack of the capturing code as synthetic exception' => sub {
      $client = with_options($client, attach_stacktrace => 1);
      Fixture::Client::capture_message($client, 'hello');

      my $event = decode_json(encode_json($transport->events_sent->[0]));
      my ($exception) = $event->{exception}{values}->@*;
      my $innermost = delete($exception->{stacktrace})->{frames}[-1];
      is_deeply
        [
          $event->{message},
          $exception,
          $innermost->@{qw(abs_path lineno)},
          defined $innermost->{context_line},
          exists $event->{threads},
        ],
        [
          'hello',
          {
            value => 'hello',
            mechanism => {
              type => 'generic',
              handled => json_true,
              synthetic => json_true,
            },
          },
          $ABS_FIXTURE,
          8,
          !!1,
          !!0,
        ];
    };

    it 'attaches no stack trace to events that carry one' => sub {
      $client = with_options($client, attach_stacktrace => 1);
      my $threads = {
        values => [{ id => '1', stacktrace => { frames => [] } }],
      };
      $client->capture_event({ message => 'mine', threads => $threads });

      is_deeply
        [map { $transport->events_sent->[0]{$_} } qw(exception threads)],
        [undef, $threads];
    };

    # Messages are grouped by their text then; exceptions keep the stack of
    # the capturing code, which other languages' exceptions carry anyway
    it 'attaches no stack trace to messages by default' => sub {
      $client->capture_message('hello');
      $client->capture_exception(My::Chained->new(message => 'oops'));

      is_deeply
        [
          exists $transport->events_sent->[0]{exception},
          exists $transport->events_sent->[1]{exception}{values}[0]{stacktrace},
        ],
        [!!0, !!1];
    };

    it 'sends no fields without a value' => sub {
      $client = with_options($client, traces_sample_rate => 1); # trace of the span
      my $scope = Sentry::Scope->new(client => $client);
      my $span = Sentry::Tracing::Span->new(
        propagation_context => Sentry::Internal::Tracing::PropagationContext->new,
      )->set_attribute('sentry.op' => 'task');
      $scope->set_span($span);
      $client->capture_message('hello', undef, undef, $scope);

      my $event = decode_json(encode_json($transport->events_sent->[0]));
      is_deeply
        [[sort keys $event->%*], [sort keys $event->{contexts}{trace}->%*]],
        [
          [qw(
            contexts environment event_id level message modules platform
            server_name timestamp
          )],
          [qw(op span_id trace_id)],
        ];
    };

    it 'leaves the hint of the caller alone' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub ($event, $hint) {
        $hint->{added} = 1;
        return $event;
      });
      my %hint = (event_id => 'abc');

      $client->capture_message('hello', undef, \%hint, $scope);

      is_deeply \%hint, { event_id => 'abc' };
    };

    it 'w/ scope' => sub {
      my %tags = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => { %tags });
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
      my %tags = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => { %tags });
      my $event = { event => 'happened' };
      $client->capture_event($event, undef, $scope);

      is $transport->events_sent->@*, 1, 'Event was sent';

      my %event = $transport->events_sent->[0]->%*;
      is_deeply $event{tags}, \%tags;
    };

    it 'updates scope' => sub {
      my %tags = (foo => 'bar', bar => 'baz');
      my $scope = Sentry::Scope->new(tags => { %tags });
      my $event = { event => 'happened' };
      $client->capture_event(
        $event,
        { capture_context => { tags => { foo => 'baz' } } },
        $scope,
      );

      is $transport->events_sent->@*, 1, 'Event was sent';

      my %event = $transport->events_sent->[0]->%*;
      is_deeply $event{tags}, { %tags, foo => 'baz' };
    };
  };

  describe 'capture_exception()' => sub {
    it 'captures a string' => sub {
      $client->capture_exception("boom\n");

      is_deeply sent_values($transport), [
        {
          type => 'Error',
          value => 'boom',
          mechanism => { type => 'generic', handled => json_true },
        },
      ];
    };

    it 'captures an exception object' => sub {
      $client->capture_exception(My::Chained->new(message => 'oops'));

      is_deeply sent_values($transport), [
        {
          type => 'My::Chained',
          module => 'My::Chained',
          value => 'oops',
          mechanism => { type => 'generic', handled => json_true },
        },
      ];
    };

    it 'takes the mechanism from the hint' => sub {
      $client->capture_exception("boom\n", {
        mechanism => { type => 'mojolicious', handled => 0 },
      });

      is_deeply sent_values($transport)->[0]{mechanism}, {
        type => 'mojolicious',
        handled => json_false,
      };
    };

    it 'captures causes as linked exceptions, oldest first' => sub {
      my $exception = My::Chained->new(
        message => 'top',
        cause => My::Chained->new(message => 'root'),
      );
      $client->capture_exception($exception, {
        mechanism => { type => 'cgi', handled => 0 },
      });

      is_deeply sent_values($transport), [
        {
          type => 'My::Chained',
          module => 'My::Chained',
          value => 'root',
          mechanism => {
            type => 'chained',
            handled => json_false,
            source => 'cause',
            exception_id => 1,
            parent_id => 0,
          },
        },
        {
          type => 'My::Chained',
          module => 'My::Chained',
          value => 'top',
          mechanism => {
            type => 'cgi',
            handled => json_false,
            exception_id => 0,
          },
        },
      ];
    };

    it 'reports the capture location of exceptions without stack trace' => sub {
      my $exception = My::Chained->new(message => 'oops');
      Fixture::Client::capture_exception($client, $exception);
      my $innermost = sent_exceptions($transport)->[0]{stacktrace}{frames}[-1];

      is_deeply [$innermost->@{qw(abs_path lineno)}], [$ABS_FIXTURE, 12];
    };

    it 'leaves it out if an integration says it tells nothing' => sub {
      $client->capture_event(
        Sentry::Internal::Client::ExceptionEvent->new(
          core => Sentry::Internal::Client::Cores->of($client),
          capture_site_stack => 0,
        )->event(My::Chained->new(message => 'oops')),
      );

      is_deeply sent_exceptions($transport), [
        {
          type => 'My::Chained',
          module => 'My::Chained',
          value => 'oops',
          mechanism => { type => 'generic', handled => json_true },
        },
      ];
    };

    it 'sends no source context without include_source_context' => sub {
      $client = with_options($client, include_source_context => 0);
      $client->capture_exception("boom\n");

      my $innermost = sent_exceptions($transport)->[0]{stacktrace}{frames}[-1];
      is_deeply [$innermost->{abs_path}, exists $innermost->{context_line}],
        [$ABS_FILE, ''];
    };

    it 'sends no stack trace for causes without one' => sub {
      $client->capture_exception(
        My::Chained->new(
          message => 'top',
          cause => My::Chained->new(message => 'root'),
        ),
      );

      is_deeply
        [map { exists $_->{stacktrace} } sent_exceptions($transport)->@*],
        [!!0, !!1];
    };

    it 'applies in_app_include and in_app_exclude' => sub {
      $client = with_options(
        $client,
        in_app_include => ['Local::Spec'],
        in_app_exclude => ['main'],
      );
      $client->capture_exception("boom\n");
      my %in_app = map {
        ($_->{module} // 'script' => $_->{in_app})
      } sent_exceptions($transport)->[0]{stacktrace}{frames}->@*;

      is_deeply [@in_app{qw(script Local::Spec)}], [json_false, json_true];
    };

    it 'locates application files by the project root' => sub {
      $client = with_options($client, project_root => '/srv/app');
      my %options = Sentry::Internal::Client::Cores->of(
        $client,
      )->stacktrace_options;

      is $options{origin}->project_root, '/srv/app';
    };

    it 'captures an unblessed reference' => sub {
      $client->capture_exception({
        code => 42,
        deep => { a => { b => { c => 1 } } },
      });

      is_deeply sent_values($transport), [
        {
          type => 'HASH',
          value =>
            qq[{\n  "code" => 42,\n  "deep" => {\n    "a" => {\n] .
            qq[      "b" => "HASH(...)"\n    }\n  }\n}\n],
          mechanism => { type => 'generic', handled => json_true },
        },
      ];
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
      $client = with_options($client, before_send => sub ($event, $hint) {
        $event->{dist} = 'abc';
        return $event;
      });

      $client->capture_message('katze');
      $transport->expect_to_have_sent_once;
      $transport->expect_to_have_sent_data(dist => 'abc');
    };

    it 'discards the event without error and returns undef' => sub {
      $client = with_options($client, before_send => sub ($event, $hint) {
        return undef;
      });

      my $event_id;
      my $stderr = stderr_of { $event_id = $client->capture_message('katze') };
      is_deeply [$event_id, $transport->events_sent, $stderr], [undef, [], ''];
    };

    it 'gets the original exception in the hint' => sub {
      my $hint;
      $client = with_options($client, before_send => sub ($event, $given_hint) {
        $hint = $given_hint;
        return $event;
      });
      my $exception = My::Error->new;

      $client->capture_exception($exception, { capture_context => undef });

      is_deeply $hint, {
        original_exception => $exception,
        capture_context => undef,
        attachments => [],
      };
    };

    # Objects of the SDK would show other fields (line) and no source
    it 'and event processors get the stack traces as they are sent' => sub {
      my %seen;
      my $record = sub ($by, $event) {
        push $seen{$by}->@*,
          map {
            my $stacktrace = $_->{stacktrace};
            [ref $stacktrace, ref $stacktrace->{frames}[0]];
          }
            map { (($event->{$_} // {})->{values} // [])->@* }
            qw(exception threads);
        $seen{last} = $event;
        return $event;
      };
      $client = with_options(
        $client,
        attach_stacktrace => 1,
        before_send => sub ($event, $) { $record->(before_send => $event) },
      );
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub ($event, $) {
        $record->(processor => $event);
      });

      $client->capture_exception(My::Error->new, undef, $scope);
      $client->capture_message('stack', undef, undef, $scope);
      my @sent =
        map { decode_json(encode_json($_)) } $transport->events_sent->@*;
      my $frame = $sent[0]{exception}{values}[0]{stacktrace}{frames}[-1];

      # JSON booleans of the decoded event equal perl's of the hook's
      is_matching
        [
          $seen{processor},
          $seen{before_send},
          $seen{last}{threads},
          [sort grep { $_ ne 'vars' } keys $frame->%*],
        ],
        [
          [[HASH => 'HASH'], [HASH => 'HASH']],
          [[HASH => 'HASH'], [HASH => 'HASH']],
          $sent[1]{threads},
          [qw(
            abs_path context_line filename function in_app lineno post_context
            pre_context
          )],
        ];
    };
  };

  # Spec: foundations/client/data-collection/#user-set-data-and-scrubbing
  # What the SDK collected is scrubbed, what the application set is not
  describe 'scrubbing' => sub {
    my $sent = sub ($event, %options) {
      my $seen;
      my $keep = sub ($event, $) { $seen = $event };
      $client = with_options($client, %options, before_send => $keep);
      $client->capture_event($event);
      return $seen;
    };
    my %data = (
      password => 'hunter2',
      nested => { api_key => 'abc', list => [{ token => 'x' }], n => 1 },
      ip_address => '192.0.2.1',
    );
    my %scrubbed = (
      password => '[Filtered]',
      nested => {
        api_key => '[Filtered]',
        list => [{ token => '[Filtered]' }],
        n => 1,
      },
      ip_address => '[Filtered]',
    );

    # The variables of the first frame of an exception, as sent
    my $sent_vars = sub ($vars, %options) {
      my $event =
        $sent->(
          {
            exception => {
              values => [
                {
                  type => 'Error',
                  stacktrace => {
                    frames => [{ function => 'run', vars => $vars }],
                  },
                },
              ],
            },
          },
          %options,
        );
      return $event->{exception}{values}[0]{stacktrace}{frames}[0]{vars};
    };

    it 'sends the user, extra data, contexts and tags as they were set' => sub {
      my $event =
        $sent->({
          message => 'scrubbed',
          extra => { %data },
          user => { id => 1, %data },
          contexts => { app => { secret => 's' } },
          tags => { token => 't' },
        });

      is_deeply [@$event{qw(extra user contexts tags)}],
        [
          { %data },
          { id => 1, %data },
          {
            app => { secret => 's' },
            runtime => $event->{contexts}{runtime},
            os => $event->{contexts}{os},
          },
          { token => 't' },
        ];
    };

    # https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing
    it 'leaves the messages, breadcrumbs and request the application sets' => sub {
      my %set = (
        logentry => {
          message => 'Fetching %s failed',
          params => ['password', 'https://jane:pw@example.com/'],
          formatted => 'Fetching https://jane:pw@example.com/ failed',
        },
        breadcrumbs => [{ message => 'Sent Bearer abc123', data => { %data } }],
        request => {
          url => 'https://example.com/?token=abc#t',
          headers => [['Authorization', 'Basic x'], ['Accept', '*/*']],
          cookies => 'sessionid=abc',
        },
      );
      my $event = $sent->({ %set });

      is_deeply { map { ($_ => $event->{$_}) } keys %set }, \%set;
    };

    it 'filters headers in variables like those of the request' => sub {
      my %headers = (
        cookie => 'sessionid=abc',
        env => {
          HTTP_COOKIE => 'a=1',
          HTTP_X_FORWARDED_FOR => '192.0.2.1',
          HTTP_REFERER => 'https://example.com/?token=abc',
        },
        'X-Forwarded-Email' => 'jane@example.com',
      );

      is_deeply $sent_vars->({ '%headers' => { %headers } }), {
        '%headers' => {
          cookie => '[Filtered]',
          env => {
            HTTP_COOKIE => '[Filtered]',
            HTTP_X_FORWARDED_FOR => '[Filtered]',
            HTTP_REFERER => 'https://example.com/?token=[Filtered]',
          },
          'X-Forwarded-Email' => '[Filtered]',
        },
      };
    };

    it 'filters the variables of stack trace frames' => sub {
      my $frames = sub (%vars) {
        { frames => [{ function => 'run', vars => { %vars } }] };
      };
      my $event =
        $sent->({
          exception => {
            values => [
              {
                type => 'Error',
                stacktrace => $frames->('$token' => 't', '%headers' => {
                  %data,
                }),
              },
            ],
          },
          threads => {
            values => [
              { stacktrace => $frames->('$password' => 'p', '$a' => 1) },
            ],
          },
        });

      is_deeply
        [
          $event->{exception}{values}[0]{stacktrace},
          $event->{threads}{values}[0]{stacktrace},
        ],
        [
          $frames->('$token' => '[Filtered]', '%headers' => { %scrubbed }),
          $frames->('$password' => '[Filtered]', '$a' => 1),
        ];
    };

    it 'keeps personal data with send_default_pii' => sub {
      is_deeply
        $sent_vars->(
          { '%h' => { ip_address => '192.0.2.1', password => 'p' } },
          send_default_pii => 1,
        ),
        { '%h' => { ip_address => '192.0.2.1', password => '[Filtered]' } };
    };

    it 'filters the pii_denylist only without send_default_pii' => sub {
      my @vars = map {
        $sent_vars->(
          { '%h' => { birth_date => 'b', city => 'c' } },
          pii_denylist => ['birth_date'],
          send_default_pii => $_,
        )
      } !!0, !!1;

      is_deeply \@vars, [
        { '%h' => { birth_date => '[Filtered]', city => 'c' } },
        { '%h' => { birth_date => 'b', city => 'c' } },
      ];
    };

    it 'scrubs with the event_scrubber given instead' => sub {
      my $scrubber = Sentry::DataScrubber->new(denylist => ['customer']);

      is_deeply
        $sent_vars->(
          { '%h' => { customer => 'c', %data } },
          event_scrubber => $scrubber,
        ),
        { '%h' => { %scrubbed, customer => '[Filtered]' } };
    };

    it 'scrubs nothing with a false event_scrubber' => sub {
      is_deeply $sent_vars->({ '%h' => { %data } }, event_scrubber => 0), {
        '%h' => { %data },
      };
    };
  };

  describe 'ignore_errors' => sub {
    before each => sub {
      $client = with_options($client, ignore_errors => [
        'My::Error',
        'HASH',
        qr/^ignore me/,
      ]);
    };

    it 'drops exceptions of the given classes and their subclasses' => sub {
      is_deeply
        [
          $client->capture_exception(My::Error->new),
          $client->capture_exception(My::Error::Sub->new),
          $client->capture_exception({ code => 42 }),
          $transport->events_sent,
        ],
        [undef, undef, undef, []];
    };

    it 'drops exceptions whose message matches a regex' => sub {
      is_deeply
        [$client->capture_exception("ignore me\n"), $transport->events_sent],
        [undef, []];
    };

    # As before values lost the place perl appends
    it 'matches regexes against the message with its place, too' => sub {
      $client = with_options($client, ignore_errors => [
        qr{ at /x/My/Db\.pm line},
      ]);
      is_deeply
        [
          $client->capture_exception("timeout at /x/My/Db.pm line 3.\n"),
          $transport->events_sent,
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
        My::Chained->new(message => 'keep me', cause => "ignore me\n"),
      );
      $client->capture_event({
        exception => {
          values => [
            { type => 'My::Error', value => 'cause' },
            { type => 'Other', value => 'keep me' },
          ],
        },
      });

      is scalar $transport->events_sent->@*, 2;
    };

    # As the event reports it, e.g. a string Mojolicious wrapped
    it 'tests the string a die handler wrapped, not the wrapper' => sub {
      $client = with_options($client, ignore_errors => ['Error']);
      my $wrapper = My::Error->new;
      Sentry::Internal::Stacktrace::Registry->record_wrapping(
        $wrapper,
        "boom\n",
      );
      is_deeply [$client->capture_exception($wrapper), $transport->events_sent],
        [undef, []];
    };

    # E.g. DBIx::Class::Exception[40001]: the class and the DBI error
    it 'drops objects by the type an integration found out' => sub {
      $client = with_options($client, ignore_errors => ['My::Error[40001]']);
      my ($deadlock, $other) = (My::Error->new, My::Error->new);
      Sentry::Internal::Stacktrace::Registry->record_type(
        $deadlock,
        'My::Error[40001]',
      );
      $client->capture_exception($_) for $deadlock, $other;

      is_deeply
        [map { thrown_exception($_)->{type} } $transport->events_sent->@*],
        ['My::Error'];
    };

    # As the spec orders it: after the event processors
    it 'tests the event as the event processors left it' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub ($event, $) {
        thrown_exception($event)->{value} =~ s/keep/ignore/;
        return $event;
      });
      $client->capture_exception("keep me\n", undef, $scope);

      is_deeply $transport->events_sent, [];
    };

    it 'does not take objects for their reference type' => sub {
      $client->capture_exception(My::Chained->new(message => 'hash based'));

      is scalar $transport->events_sent->@*, 1;
    };
  };

  describe 'sample_rate' => sub {
    it 'drops errors but not spans' => sub {
      $client = with_options(
        $client,
        sample_rate => 0,
        traces_sample_rate => 1,
      );
      my $scope = Sentry::Scope->new(client => $client);
      Sentry::Scope->use_scopes(Sentry::Scope->new, $scope, sub {
        $scope->start_span({ name => 'kept', parent_span => undef })->end;
      });
      $client->flush;

      is_deeply
        [
          $client->capture_message('dropped'),
          $client->capture_exception('dropped'),
          [map { $_->type } map { $_->items->@* } $transport->envelopes->@*],
        ],
        [undef, undef, ['span']];
    };
  };

  describe 'event processors' => sub {
    it 'drops the event if a processor returns undef' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub { undef });
      $scope->add_event_processor(sub { die 'must not be called' });

      is_deeply
        [
          $client->capture_message('foo', undef, undef, $scope),
          $transport->events_sent,
        ],
        [undef, []];
    };
  };

  describe 'process_event of its integrations' => sub {
    my $processing = sub (@marks) {
      return map { My::Integration::Processing->new(mark => $_) } @marks;
    };
    my $client_with = sub (@integrations) {
      return Sentry::Client->new(transport => $transport, options => {
        default_integrations => 0,
        integrations => [@integrations],
      });
    };
    my $processed_by = sub () {
      return [map { $_->{extra}{processed_by} } $transport->events_sent->@*];
    };

    after each => sub { Sentry::Internal::Process->reset_for_tests };

    it 'runs after the processors of the scope, before the global ones' => sub {
      my $scope = Sentry::Scope->new;
      my $mark = sub ($name) {
        return sub ($event, $) {
          push $event->{extra}{processed_by}->@*, $name;
          return $event;
        };
      };
      $scope->add_event_processor($mark->('scope'));
      $scope->add_error_processor($mark->('error'));
      Sentry::Scope::add_global_event_processor($mark->('global'));

      $client_with->($processing->(qw(first second)))->capture_exception(
        "failed\n",
        undef,
        $scope,
      );

      is_deeply $processed_by->(), [[qw(error scope first second global)]];
    };

    it 'runs without the error processors for events without exception' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_error_processor(sub ($event, $) {
        push $event->{extra}{processed_by}->@*, 'error';
        return $event;
      });

      $client_with->($processing->('integration'))->capture_message(
        'hello',
        undef,
        undef,
        $scope,
      );

      is_deeply $processed_by->(), [['integration']];
    };

    it 'gets the client; other clients do not apply it' => sub {
      my ($integration) = $processing->('integration');
      my $client = $client_with->($integration);
      my $other = $client_with->();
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
          $processing->('integration'),
        )->capture_message('hello');
      };

      is_deeply [defined $event_id, $stderr, $processed_by->()],
        [!!1, '', [['integration']]];
    };

    it 'runs for events captured without a scope' => sub {
      $client_with->($processing->('integration'))->capture_message('hello');

      is_deeply $processed_by->(), [['integration']];
    };

    it 'drops the event if it returns undef, counted as by an event processor' => sub {
      my ($after) = $processing->('after');
      my $event_id = $client_with->(
        My::Integration::Dropping->new,
        $after,
      )->capture_message('hello');

      is_deeply
        [
          $event_id,
          $transport->events_sent,
          $after->clients,
          $transport->discarded_events,
        ],
        [
          undef,
          [],
          [],
          [{ reason => 'event_processor', category => 'error', quantity => 1 }],
        ];
    };
  };

  # https://develop.sentry.dev/sdk/foundations/client/hooks/#callback-error-isolation:
  # an error-level log naming the processor, the event dropped as a
  # callback error
  describe 'a processor that fails' => sub {
    # What is sent, the log and the client reports, with $setup (given the
    # scope) in effect
    my $outcome_with = sub ($client, $setup = sub ($) {}) {
      my $scope = Sentry::Scope->new;
      $setup->($scope);
      my $stderr =
        stderr_of { $client->capture_message('hello', undef, undef, $scope); };
      Sentry::Internal::Process->reset_for_tests;
      return [$transport->events_sent, $stderr, $transport->discarded_events];
    };
    my $plain = sub () {
      return Sentry::Client->new(transport => $transport, options => {
        default_integrations => 0,
      });
    };
    my $dropped = sub ($log) {
      return [
        [],
        "[Sentry] ERROR: $log\n",
        [{ reason => 'callback_error', category => 'error', quantity => 1 }],
      ];
    };

    it 'is an integration' => sub {
      my $failing = Sentry::Client->new(transport => $transport, options => {
        default_integrations => 0,
        integrations => [My::Integration::Dropping->new(failure => "broken\n")],
      });

      is_deeply $outcome_with->($failing),
        $dropped->(
          'My::Integration::Dropping failed, dropping the event: broken',
        );
    };

    it 'is a global event processor' => sub {
      is_deeply
        $outcome_with->($plain->(), sub ($) {
          Sentry::Scope::add_global_event_processor(sub { die "broken\n" });
        }),
        $dropped->(
          'A global event processor failed, dropping the event: broken',
        );
    };

    it 'is an event processor of a scope' => sub {
      is_deeply
        $outcome_with->($plain->(), sub ($scope) {
          $scope->add_event_processor(sub { die "broken\n" });
        }),
        $dropped->('An event processor failed, dropping the event: broken');
    };

    it 'returns no event' => sub {
      is_deeply
        $outcome_with->($plain->(), sub ($scope) {
          $scope->add_event_processor(sub { 'not an event' });
        }),
        $dropped->(
          'An event processor failed, dropping the event: it returned no event',
        );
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
          "[Sentry] ERROR: before_send failed, dropping the event: broken\n",
          [],
        ];
    };

    it 'of callbacks returning no event are callback errors' => sub {
      $client = with_options($client, before_send => sub { 'not an event' });

      my $event_id;
      my $stderr = stderr_of { $event_id = $client->capture_message('x') };

      is_deeply
        [
          $event_id,
          $stderr,
          $transport->events_sent,
          $transport->discarded_events,
        ],
        [
          undef,
          '[Sentry] ERROR: before_send failed, dropping the event:' .
            " it returned no event\n",
          [],
          [{ reason => 'callback_error', category => 'error', quantity => 1 }],
        ];
    };

    it 'of the SDK are logged and return undef' => sub {
      stub('Sentry::Internal::Client::EventPipeline', 'step_normalize', sub {
        die "sdk broken\n";
      });

      my $event_id;
      my $stderr = stderr_of { $event_id = $client->capture_message('x') };

      is_deeply [$event_id, $stderr],
        [
          undef,
          "[Sentry] ERROR: normalize failed, dropping the event: sdk broken\n",
        ];
    };
  };

  describe 'client reports' => sub {
    my $discarded = sub ($reason, $category, $quantity = 1) {
      return {
        reason => $reason,
        category => $category,
        quantity => $quantity,
      };
    };
    it 'count events dropped by sampling and ignore options' => sub {
      $client = with_options($client, sample_rate => 0);
      $client->capture_message('sampled out');
      $client = with_options($client, sample_rate => 1);
      $client = with_options($client, ignore_errors => [qr/ignored/]);
      $client->capture_exception("ignored\n");

      is_deeply $transport->discarded_events, [
        $discarded->(event_processor => 'error'),
        $discarded->(sample_rate => 'error'),
      ];
    };

    it 'count events dropped by event processors and callbacks' => sub {
      my $scope = Sentry::Scope->new;
      $scope->add_event_processor(sub { undef });
      $client->capture_message('processed', undef, undef, $scope);
      $client = with_options($client, before_send => sub { undef });
      $client->capture_message('dropped');

      is_deeply $transport->discarded_events, [
        $discarded->(before_send => 'error'),
        $discarded->(event_processor => 'error'),
      ];
    };

    it 'count failures of callbacks and of the SDK' => sub {
      $client = with_options($client, before_send => sub { die "broken\n" });
      stderr_of { $client->capture_message('x') };
      stub('Sentry::Internal::Client::EventPipeline', 'step_normalize', sub {
        die "sdk broken\n";
      });
      stderr_of { $client->capture_event({ message => 'y' }) };

      is_deeply $transport->discarded_events, [
        $discarded->(callback_error => 'error'),
        $discarded->(internal_sdk_error => 'error'),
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
            runtime => { name => 'perl', version => sprintf('%vd', $^V) },
            os => { name => $os_name, version => $os_version },
          },
        ];
    };

    it 'keeps contexts of the event' => sub {
      $client->capture_event({
        contexts => { runtime => { name => 'mine' } },
      });

      is_deeply $transport->events_sent->[0]{contexts}{runtime}, {
        name => 'mine',
      };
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
      my %extra = (object => $object, deep => { a => { b => 1 } });
      $extra{node}{self} = $extra{node} = {};
      my $scope = Sentry::Scope->new(client => $client, extra => \%extra);
      $scope->add_breadcrumb({
        message => 'crumb',
        data => { object => $object },
      });

      $client->capture_message('foo', undef, undef, $scope);

      my $event = $transport->events_sent->[0];
      is_deeply [$event->{extra}, $event->{breadcrumbs}{values}[0]{data}],
        [
          {
            object => "$object",
            deep => { a => '[Object]' },
            node => { self => '[Circular ~]' },
          },
          { object => "$object" },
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
        my $sum = 1;
        $sum += $count->($_) for @values;
        return $sum;
      };

      local $SIG{ALRM} = sub { die "timeout\n" };
      alarm 10;
      $client->capture_event({
        message => 'big',
        extra => { a => $shared, b => $shared },
      });
      alarm 0;
      my $event = $transport->events_sent->[0];

      # Beyond the budget, each level still has its items
      is_deeply
        [
          $count->($event->{extra}) <= 100_000 + 4 * 1000,
          $event->{extra}{a}[0][0][0][0],
          $event->{extra}{b},
        ],
        [!!1, 'x', '[Array]'];
    };

    it 'cuts strings of breadcrumbs and request data' => sub {
      $client = with_options($client, max_value_length => 5);
      my $scope = Sentry::Scope->new(client => $client);
      $scope->add_breadcrumb({
        message => 'SELECT 1',
        data => { x => 'yyyyyy' },
      });

      $client->capture_event(
        { request => { headers => { Referer => 'https://example.com' } } },
        undef,
        $scope,
      );

      my $event = $transport->events_sent->[0];
      is_deeply
        [
          $event->{request},
          $event->{breadcrumbs}{values}[0]->@{qw(message data)},
        ],
        [{ headers => { Referer => 'ht...' } }, 'SE...', { x => 'yy...' }];
    };

    it 'takes breadcrumbs given wrapped, before those of the scope' => sub {
      my $scope = Sentry::Scope->new(client => $client);
      $scope->add_breadcrumb({ message => 'scope', timestamp => 1 });

      $client->capture_event(
        {
          message => 'wrapped',
          breadcrumbs => { values => [{ message => 'event', timestamp => 2 }] },
        },
        undef,
        $scope,
      );

      is_deeply $transport->events_sent->[0]{breadcrumbs}, {
        values => [
          { message => 'event', timestamp => 2 },
          { message => 'scope', timestamp => 1 },
        ],
      };
    };

    it 'turns tags into strings of at most 200 characters' => sub {
      my $flag = 1;
      my $scope = Sentry::Scope->new(tags => {
        count => 3,
        flag => \$flag,
        bool => json_false,
        url => URI->new('https://example.com'),
        long => 'x' x 201,
        missing => undef,
        name => 'jane',
      });

      $client->capture_message('foo', undef, undef, $scope);

      # JSON shows strings and numbers apart
      is encode_json($transport->events_sent->[0]{tags}),
        encode_json({
          count => '3',
          flag => 'true',
          bool => 'false',
          url => 'https://example.com',
          long => 'x' x 197 . '...',
          name => 'jane',
        });
    };

    it 'turns tags set by before_send into strings' => sub {
      $client = with_options($client, before_send => sub ($event, $hint) {
        $event->{tags} = { count => 3 };
        return $event;
      });

      $client->capture_message('foo');

      is encode_json($transport->events_sent->[0]{tags}),
        encode_json({ count => '3' });
    };

    # https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/:
    # Relay limits messages, SDKs should not
    it 'sends messages and exception values whole' => sub {
      $client = with_options($client, max_value_length => 5);

      $client->capture_message('too long');
      $client->capture_event({
        exception => { values => [{ type => 'X', value => 'too long' }] },
      });

      is_deeply
        [
          $transport->events_sent->[0]{message},
          $transport->events_sent->[1]{exception},
        ],
        ['too long', { values => [{ type => 'X', value => 'too long' }] }];
    };
  };

  it 'keeps its integrations: they cannot be replaced' => sub {
    my $integration = My::Integration::Idle->new;
    my $client = Sentry::Client->new(transport => $transport, options => {
      default_integrations => 0,
      integrations => [$integration],
    });
    my $replaced = eval {
      Sentry::Internal::Client::Cores->of($client)->integrations([
        My::Integration::Active->new,
      ]);
      1;
    };

    is_deeply
      [
        $replaced,
        [Sentry::Internal::Client::Cores->of($client)->integrations->all],
        $client->get_integration('My::Integration::Active'),
      ],
      [undef, [$integration], undef];
  };

  # Not those whose module the application never loaded
  it 'lists the active integrations in a copy of the sdk metadata' => sub {
    my $client = Sentry::Client->new(transport => $transport, options => {
      _metadata => { sdk => { name => 'sentry.perl' } },
      default_integrations => 0,
      integrations => [
        My::Integration::Active->new,
        My::Integration::Idle->new,
      ],
    });
    Sentry::Internal::Client::Cores->of($client)->setup_integrations;

    $client->capture_message('hello');

    is_deeply
      [$transport->events_sent->[0]{sdk}, $client->get_options->sdk_metadata],
      [
        { name => 'sentry.perl', integrations => ['My::Integration::Active'] },
        { name => 'sentry.perl' },
      ];
  };

  # The options are read-only and shared by all events
  it 'lets before_send change the sdk metadata of its event only' => sub {
    my $client = Sentry::Client->new(transport => $transport, options => {
      _metadata => {
        sdk => { name => 'sentry.perl', packages => [{ name => 'cpan:A' }] },
      },
      default_integrations => 0,
      before_send => sub ($event, $) {
        push $event->{sdk}{packages}->@*, { name => 'cpan:B' };
        $event->{sdk}{packages}[0]{version} = '1';
        return $event;
      },
    });

    $client->capture_message('hello');

    is_deeply
      [$transport->events_sent->[0]{sdk}, $client->get_options->sdk_metadata],
      [
        {
          name => 'sentry.perl',
          packages => [
            { name => 'cpan:A', version => '1' },
            { name => 'cpan:B' },
          ],
        },
        { name => 'sentry.perl', packages => [{ name => 'cpan:A' }] },
      ];
  };

  it 'returns the event id of sent events' => sub {
    my $event_id = $client->capture_message('hello');

    is $event_id, $transport->events_sent->[0]{event_id};
  };

  # Which hosts are private: see t/dsn.t
  it 'warns about DSNs without encryption, except for private networks' => sub {
    my @dsns = qw(
      http://k@sentry.example.com/1 https://k@sentry.example.com/1
      http://k@10.1.2.3/1
    );
    my @warned = map {
      my $dsn = $_;
      Sentry::Internal::Process->reset_for_tests;
      my $stderr = stderr_of {
        Sentry::Client->new(options => { dsn => $dsn })
      };
      !!($stderr =~ /unencrypted/);
    } @dsns;

    is_deeply \@warned, [!!1, !!0, !!0];
  };

  describe 'flush()' => sub {
    it 'waits for the transport' => sub {
      my $flushed = $client->flush(3);

      is_deeply [$flushed, $transport->flushes], [1, [3]];
    };

    it 'tells the transport in seconds how long sending may take' => sub {
      my $timed = My::Transport::Timed->new;
      Sentry::Client->new(transport => $timed)->flush(3);

      is_deeply $timed->sending_within, [3];
    };

    # E.g. in the application's error handling. A transport may catch its
    # failures with eval, as do HTTP::Tiny and Mojo::IOLoop.
    it "leaves the application's \$@ alone" => sub {
      stub(ref $transport, 'flush', sub (@) { eval { 1 } });
      my @errsv;
      for my $method (qw(flush close)) {
        local $@ = "the application's error\n";
        $client->$method(1);
        push @errsv, $@;
      }

      is_deeply \@errsv, [("the application's error\n") x 2];
    };
  };

  # What Sentry::Transport defines, the client calls on any transport
  describe 'a transport implementing send_envelope only' => sub {
    it 'sends, flushes, disconnects and closes' => sub {
      my $minimal = My::Transport::Minimal->new;
      my $client = Sentry::Client->new(transport => $minimal);

      my $event_id = $client->capture_message('sent');
      my $flushed = $client->flush(1);
      Sentry::Internal::Client::Cores->of($client)->disconnect;
      my $closed = $client->close(1);

      is_deeply
        [
          [map { $_->headers->{event_id} } $minimal->envelopes->@*],
          $flushed,
          $closed,
          $minimal->request_timeout,
        ],
        [[$event_id], 1, 1, undef];
    };
  };

  describe 'buffers' => sub {
    # Relay rejects an empty trace header, as it would without one
    it 'sends spans without trace header once the client is gone' => sub {
      my $memory = Sentry::Transport::Memory->new;
      my $gone = Sentry::Client->new(transport => $memory, options => {
        dsn => 'https://public@o42.ingest.example.com/1',
      });
      my $buffers = Sentry::Internal::Client::Cores->of($gone)->scheduler;
      my $payload = { trace_id => 'a' x 32, span_id => 'b' x 16 };
      $buffers->add(span => { payload => $payload, root => undef });
      undef $gone;
      $buffers->send_all;

      is_deeply
        [
          map {
            [$_->headers->{trace}, $_->items->[0]->payload]
          } $memory->envelopes->@*,
        ],
        [[undef, { version => 2, items => [$payload] }]];
    };
  };

  describe 'close()' => sub {
    it 'flushes and stops capturing' => sub {
      my $flushed = $client->close(3);
      my $event_id = $client->capture_message('too late');

      is_deeply
        [$flushed, $transport->flushes, $event_id, $transport->events_sent],
        [1, [3], undef, []];
    };
  };
};

runtests;
