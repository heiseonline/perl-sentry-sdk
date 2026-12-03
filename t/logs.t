use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Sentry::Client::Buffer;
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::JSON qw(decode_json encode_json true);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Transport::Memory;
use Sys::Hostname qw(hostname);

my $transport;

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport, release => '1.0', %options });
  return;
}

# The logs of each envelope as Sentry gets them, without their timestamp
sub sent_batches () {
  return [
    map {
      my $envelope = $_;
      [
        map {
          my %log = $_->%*;
          delete $log{timestamp};
          \%log;
        } map { decode_json(encode_json($_->payload))->{items}->@* }
        grep { $_->type eq 'log' } $envelope->items->@*
      ]
    } $transport->envelopes->@*
  ];
}

sub sent_logs () {
  Sentry::SDK->flush;
  return [map { $_->@* } sent_batches->@*];
}

sub attributes (%attributes) {
  my %defaults = (
    'sentry.sdk.name'    => 'sentry.perl',
    'sentry.sdk.version' => "$Sentry::SDK::VERSION",
    'sentry.environment' => 'production',
    'sentry.release'     => '1.0',
    'server.address'     => hostname(),
  );
  my %all = (%defaults, %attributes);
  return {
    map {
      my $value = $all{$_};
      (   $_ => ref $value eq 'HASH'
        ? $value
        : { type => 'string', value => $value })
    } grep { defined $all{$_} } keys %all
  };
}

sub trace_id () {
  return
    Sentry::Scope->get_isolation_scope->propagation_context->trace_id
    ->to_string;
}

describe 'Sentry::SDK->logger' => sub {
  before each => sub {
    Sentry::Scope->_reset;
    init();
  };

  it 'sends logs with the trace and the default attributes' => sub {
    Sentry::SDK->logger->info('Cache warmed up');

    is_deeply sent_logs,
      [{
        level           => 'info',
        severity_number => 9,
        body            => 'Cache warmed up',
        trace_id        => trace_id,
        attributes      => attributes(),
      }];
  };

  it
    'formats templates and sends template, parameters and typed attributes' =>
    sub {
      Sentry::SDK->logger->warn(
        'Order %s of %s failed',
        [42, 'jane'],
        {
          ratio   => 0.5,
          flag    => \1,
          ids     => [1, 2],
          mixed   => [1, 'a'],
          nested  => { a => 1 },
          missing => undef,
          text    => '42',
          float   => 1.0,
          huge    => 18446744073709551615,
          native  => !!1,
        }
      );

      is_deeply sent_logs,
      [{
        level           => 'warn',
        severity_number => 13,
        body            => 'Order 42 of jane failed',
        trace_id        => trace_id,
        attributes      => attributes(
          'sentry.message.template'    => 'Order %s of %s failed',
          'sentry.message.parameter.0' => { type => 'integer', value => 42 },
          'sentry.message.parameter.1' => 'jane',
          ratio  => { type => 'double',  value => 0.5 },
          flag   => { type => 'boolean', value => true },
          ids    => { type => 'array',   value => [1, 2] },
          mixed  => '[1,"a"]',
          nested => '{"a":1}',
          text   => '42',
          float  => { type => 'double', value => 1 },
          huge   => '18446744073709551615',
          native => $] >= 5.036 ? { type => 'boolean', value => true } : '1',
        ),
      }];
    };

  it 'has a method per level' => sub {
    Sentry::SDK->logger->$_($_) for qw(trace debug info warn error fatal);

    is_deeply [map { [$_->@{qw(level severity_number body)}] } sent_logs->@*],
      [
        [trace => 1,  'trace'],
        [debug => 5,  'debug'],
        [info  => 9,  'info'],
        [warn  => 13, 'warn'],
        [error => 17, 'error'],
        [fatal => 21, 'fatal'],
      ];
  };

  it 'links logs to the active span' => sub {
    init(traces_sample_rate => 1);
    my $transaction = Sentry::SDK->start_transaction({ name => 'job' });
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->set_span($transaction);
      Sentry::SDK->logger->info('in the job');
    });
    my ($log) = sent_logs->@*;

    is_deeply [$log->{trace_id}, $log->{span_id}],
      ["@{[ $transaction->trace_id ]}", "@{[ $transaction->span_id ]}"];
  };

  it 'sends the user only with send_default_pii' => sub {
    Sentry::SDK->set_user(
      { id => 7, username => 'jane', email => 'jane@example.com' });
    Sentry::SDK->logger->info('without');
    my @logs = sent_logs->@*;
    init(send_default_pii => 1);
    Sentry::SDK->logger->info('with');
    push @logs, sent_logs->@*;

    is_deeply [map { $_->{attributes} } @logs],
      [
        attributes(),
        attributes(
          'user.id'    => '7',
          'user.name'  => 'jane',
          'user.email' => 'jane@example.com',
        ),
      ];
  };

  it 'passes logs to before_send_log, which may change or drop them' => sub {
    my $stderr = capture_stderr {
      init(
        before_send_log => sub ($log, $hint) {
          die "broken\n" if $log->{body} eq 'fail';
          return undef   if $log->{body} eq 'drop';
          $log->{attributes}{seen} = 1;
          return $log;
        }
      );
      Sentry::SDK->logger->info($_) for qw(keep drop fail);
    };
    my $logs = sent_logs;

    is_deeply [
      [map { [$_->{body}, $_->{attributes}{seen}] } $logs->@*],
      [map { $_->{category} } $transport->discarded_events->@*],
      [map { $_->{reason} } $transport->discarded_events->@*],
      $stderr,
      ],
      [
        [[keep => { type => 'integer', value => 1 }]],
        [qw(log_byte log_item log_byte log_item)],
        [qw(before_send before_send callback_error callback_error)],
        "[Sentry] ERROR: before_send_log failed, dropping it: broken\n",
      ];
  };

  it 'sends batches of 100 logs right away, the rest when flushed' => sub {
    Sentry::SDK->logger->info("log $_") for 1 .. 101;
    my @before_flush = map { scalar $_->@* } sent_batches->@*;
    Sentry::SDK->flush;

    is_deeply [\@before_flush, [map { scalar $_->@* } sent_batches->@*]],
      [[100], [100, 1]];
  };

  it 'sends envelopes without trace header: a batch may span traces' => sub {
    Sentry::SDK->logger->info('one');
    Sentry::SDK->flush;
    my ($envelope) = $transport->envelopes->@*;

    is_deeply [
      [sort keys $envelope->headers->%*],
      [map { $_->headers } $envelope->items->@*]
      ],
      [
        ['sdk'],
        [{
          content_type => 'application/vnd.sentry.items.log+json',
          item_count   => 1
        }]
      ];
  };

  it 'sends what was collected when the client closes, nothing after' => sub {
    Sentry::SDK->logger->info('before');
    Sentry::SDK->close;
    Sentry::SDK->logger->info('after');

    is_deeply [map { $_->{body} } map { $_->@* } sent_batches->@*],
      ['before'];
  };

  it 'sends a batch with the next log once the first waited long enough' =>
    sub {
      Sentry::SDK->get_client->_buffers->{log}->interval(0);
      Sentry::SDK->logger->info('at once');

      is_deeply [map { $_->{body} } map { $_->@* } sent_batches->@*],
      ['at once'];
    };

  it 'drops what a before_send_log logs itself, instead of recursing' => sub {
    init(
      before_send_log => sub ($log, $) {
        Sentry::SDK->logger->info("about $log->{body}");
        return $log;
      }
    );
    Sentry::SDK->logger->info('outer');

    is_deeply [map { $_->{body} } sent_logs->@*], ['outer'];
  };

  it 'reports wrong arguments instead of dying' => sub {
    my $stderr = capture_stderr {
      Sentry::SDK->logger->info;
      Sentry::SDK->logger->info('took %d ms', ['abc'], 'extra');
    };

    is_deeply [[map { $_->{body} } sent_logs->@*], [split /\n/, $stderr]],
      [
        ['took 0 ms'],
        [
          '[Sentry] WARNING: Sentry::Logs: info without message',
          q{[Sentry] WARNING: Sentry::Logs: ignoring argument 'extra'},
        ]
      ];
  };
};

describe 'Sentry::Client::Buffer' => sub {
  my $buffer;
  before each => sub {
    $buffer = Sentry::Client::Buffer->new(
      item_type  => 'log',
      flush_size => 3,
      interval   => 5
    );
  };

  it 'is due when full or when its oldest item waited long enough' => sub {
    my @due  = map { $buffer->add($_->[0], $_->[1]) } [a => 100], [b => 101];
    my @full = ($buffer->add(c => 102), [$buffer->take], [$buffer->take]);
    my @old  = map { $buffer->add($_->[0], $_->[1]) } [d => 200], [e => 205];

    is_deeply [\@due, \@full, \@old],
      [[!!0, !!0], [!!1, [qw(a b c)], []], [!!0, !!1]];
  };

  it 'is empty in a forked child' => sub {
    $buffer->add('a');
    my $child = fork // die "fork: $!";
    if (!$child) {
      require POSIX;
      POSIX::_exit($buffer->take ? 1 : 0);
    }
    waitpid $child, 0;

    is_deeply [$? >> 8, [$buffer->take]], [0, ['a']];
  };
};

describe 'Sentry::Envelope::Item' => sub {
  it 'counts the logs of a batch the sender process parsed' => sub {
    my $envelope = Sentry::Envelope->new->add_item(
      Sentry::Envelope::Item->for_batch(log => [{ body => 'a' }, {}]));
    my ($parsed) = Sentry::Envelope->parse($envelope->serialize)->items->@*;

    is_deeply [$parsed->category, { $parsed->quantities }],
      [log_item => { log_item => 2, log_byte => length $parsed->payload }];
  };

  it 'counts the logs of a batch and their bytes in client reports' => sub {
    my $item
      = Sentry::Envelope::Item->for_batch(log => [{ body => 'a' }, {}]);

    is_deeply { $item->quantities },
      { log_item => 2, log_byte => length encode_json($item->payload) };
  };
};

runtests;
