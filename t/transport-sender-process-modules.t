use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Spec ();
use Local::HttpServer;
use POSIX ();
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Internal::Process;
use Sentry::Internal::Runtime qw(FASTCGI);
use Sentry::Transport::Http;
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(CONFIG config_payload ENVELOPE FLUSH frame);
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);

# The sender process runs once per worker: every module it loads costs
# each worker. It loads what sending needs (see
# Sentry::Internal::Transport::SenderProcess::Main), not the rest of the SDK, nor
# IO::Socket::SSL for an http Sentry.

use constant SENTRY_MODULES => [
  map {"Sentry/$_.pm"}
    qw(
    DSN
    Env
    Envelope
    Envelope/Item
    Internal/Base
    Internal/Clock
    Internal/DataCategory
    Internal/DataScrubber/Filtered
    Internal/Deadline
    Internal/Enum
    Internal/HttpStatus
    Internal/HttpTiny
    Internal/ItemType
    Internal/JSON
    Internal/Logger
    Internal/Process
    Internal/Process/Value
    Internal/Random
    Internal/ReleaseHealth/Aggregates
    Internal/SdkIo
    Internal/Steps
    Internal/Text
    Internal/Transport/Backoff
    Internal/Transport/ClientReports
    Internal/Transport/ClientReports/NoOp
    Internal/Transport/Connection
    Internal/Transport/Delivery
    Internal/Transport/Delivery/HttpTiny
    Internal/Transport/Protocol
    Internal/Transport/RateLimits
    Internal/Transport/Request
    Internal/Transport/Response
    Internal/Transport/Retry
    Internal/Transport/SenderProcess/Batches
    Internal/Transport/SenderProcess/Frame
    Internal/Transport/SenderProcess/Main
    Internal/Transport/State
    Internal/Transport/Timeout
    Internal/Try
    Internal/Type
    Internal/URL
    Internal/Value
    Result
    )
];

# What the sender's own code may use. Allowed are these and what they load
# on this perl, e.g. what HTTP::Tiny needs to connect, and the JSON codec
# Sentry::Internal::JSON picked.
use constant DEPENDENCIES => qw(
  B
  Carp
  Compress::Raw::Zlib
  Exporter
  Hash::Util
  HTTP::Tiny
  IO::Select
  IO::Socket::IP
  List::Util
  POSIX
  Scalar::Util
  Sub::Util
  Time::HiRes
  Time::Local
  constant
  feature
  mro
  overload
  strict
  warnings
);

my $OK = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";

# Local::Hermetic guards perls started by tests through PERL5OPT, loading
# modules of its own, which would count as the sender's. Both perls here
# only talk to 127.0.0.1.
my $hermetic_lib = File::Spec->rel2abs($INC{'Local/Hermetic.pm'})
  =~ s{/Local/Hermetic\.pm\z}{}r;
$ENV{PERL5OPT} =~ s/\s*\Q-I$hermetic_lib -MLocal::Hermetic=network\E//
  if defined $ENV{PERL5OPT};

sub perl (@args) {
  return ($^X, (map {"-I$_"} grep { !ref } @INC), @args);
}

# The modules the sender process had loaded when it ended, after sending
# a small and a large (compressed) envelope to $sentry
sub modules_of_sender ($sentry, %options) {
  my $dsn       = $sentry->scheme . '://key@127.0.0.1:' . $sentry->port . '/1';
  my $transport = Sentry::Transport::Http->new(
    dsn                 => Sentry::DSN->parse($dsn)->value,
    send_client_reports => 0,
    %options,
  );

  # Configured as a worker serving requests configures its sender
  Sentry::Internal::Runtime->serves_requests(FASTCGI);
  my $config = $transport->sender_process(1)->config;
  Sentry::Internal::Process->reset_for_tests;
  my @envelopes = map {
    Sentry::Internal::Event->from_hash({ message => $_ })
      ->to_envelope($transport->dsn)
      ->serialize
  } 'small', 'x' x (40 * 1024);

  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $reader, my $writer or die "pipe: $!";
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    open STDIN,  '<&', $sender or POSIX::_exit(1);
    open STDOUT, '>&', $writer or POSIX::_exit(1);
    exec perl('-MSentry::Internal::Transport::SenderProcess::Main', '-e',
      'Sentry::Internal::Transport::SenderProcess::Main->run; print "$_\n" for keys %INC'
    ) or POSIX::_exit(1);
  }
  close $sender;
  close $writer;

  # The sender ends once it got everything and sent it
  my $frames = join '', frame(CONFIG, config_payload($config)),
    (map { frame(ENVELOPE, $_) } @envelopes), frame(FLUSH, 1);
  syswrite($worker, $frames) == length $frames or die "syswrite: $!";
  shutdown $worker, 1;
  my @modules = map { chomp; $_ } <$reader>;
  waitpid $pid, 0;
  return [sort @modules], scalar $sentry->requests->@*;
}

# What the dependencies load on their own, in a perl started like the
# sender: by -m, before what PERL5OPT loads
sub allowed (@dependencies) {
  open my $loaded, '-|',
    perl((map {"-m$_"} @dependencies), '-e', 'print "$_\n" for keys %INC')
    or die "Cannot run perl: $!";
  return map { chomp; ($_ => 1) } <$loaded>;
}

# Sentry modules, exactly; other modules the dependencies do not load.
# Only modules: what they load on demand (AutoLoader's files, Config's
# parts) depends on the versions and the platform.
sub classified ($modules, @dependencies) {
  my @modules = grep {/\.pm\z/} $modules->@*;
  my $codec
    = (grep { $_ eq 'Cpanel/JSON/XS.pm' } @modules)
    ? 'Cpanel::JSON::XS'
    : 'JSON::PP';
  my %allowed = allowed(@dependencies, $codec);
  return [
    [grep {m{\ASentry/}} @modules],
    [grep { !m{\ASentry/} && !$allowed{$_} } @modules],
  ];
}

describe 'The sender process' => sub {
  it 'loads only what sending to an http Sentry needs' => sub {
    my ($modules, $requests)
      = modules_of_sender(Local::HttpServer->start(($OK) x 2));

    is_deeply [classified($modules, DEPENDENCIES), $requests],
      [[SENTRY_MODULES, []], 2];
  };

  it 'loads IO::Socket::SSL for an https Sentry' => sub {
    my ($modules, $requests) = modules_of_sender(
      Local::HttpServer->start_tls(($OK) x 2),
      ca_certs => Local::HttpServer->ca_file
    );

    is_deeply [
      classified($modules, DEPENDENCIES, 'IO::Socket::SSL'),
      !!grep({ $_ eq 'IO/Socket/SSL.pm' } $modules->@*),
      $requests
      ],
      [[SENTRY_MODULES, []], !!1, 2];
  };
};

runtests;
