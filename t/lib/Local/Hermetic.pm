package Local::Hermetic;
use Sentry::Internal::Base;

use File::Spec       ();
use IO::Socket::INET ();
use IO::Socket::IP   ();
use Socket           ();
use Test::Builder    ();

# Loaded by every test (Local::Spec loads it): the tests run the same
# whatever the developer's environment holds, and never reach the network.
# Tests that need a variable set it with local; child processes inherit
# the cleaned environment.
#
# The perls the tests start get no network either, but keep the
# environment the tests give them. The SDK's sender processes, which only
# talk to the configured DSN, run without PERL5OPT and thus unguarded.
sub import ($class, $what = 'all') {
  return if $what eq 'network';

  delete @ENV{ grep { /\ASENTRY_/ || /_proxy\z/i } keys %ENV };
  delete @ENV{qw(MOD_PERL MOD_PERL_API_VERSION GATEWAY_INTERFACE)};

  # A release of the commit CI builds (see Sentry::Internal::Release)
  delete @ENV{qw(CI_COMMIT_SHA GITHUB_SHA SOURCE_VERSION HEROKU_SLUG_COMMIT)};

  # The DSNs of the tests lead to mocks or nowhere (see above): the SDK
  # acts as deployed, as if the tests ran without harness
  $ENV{SENTRY_SEND_IN_TESTS} = 1;

  my $lib = File::Spec->rel2abs(__FILE__) =~ s{/Local/Hermetic\.pm\z}{}r;
  $ENV{PERL5OPT} = join ' ', grep {length} $ENV{PERL5OPT} // '',
    "-I$lib -MLocal::Hermetic=network"
    if ($ENV{PERL5OPT} // '') !~ /-MLocal::Hermetic/;
  return;
}

# Servers of the tests listen on the loopback interface
sub _local ($host) {
  return $host =~ /\A(?:127(?:\.\d{1,3}){3}|localhost|\[?::1\]?)\z/i;
}

# The hosts a client socket connects to, if it is one: by name or address,
# or resolved already (Mojo::IOLoop with a non-blocking resolver)
sub _peers (@args) {
  return $args[0] =~ s/:\d+\z//r if @args == 1;

  my %args = @args;
  return map { _address($_->{addr}) } $args{PeerAddrInfo}->@*
    if $args{PeerAddrInfo};
  my $address = $args{PeerHost} // $args{PeerAddr} // return ();
  return $address =~ s/:\d+\z//r;
}

sub _address ($sockaddr) {
  my $family = Socket::sockaddr_family($sockaddr);
  my $ip
    = $family == Socket::AF_INET6()
    ? (Socket::unpack_sockaddr_in6($sockaddr))[1]
    : (Socket::unpack_sockaddr_in($sockaddr))[1];
  return Socket::inet_ntop($family, $ip);
}

for my $class (qw(IO::Socket::INET IO::Socket::IP)) {
  my $new = $class->can('new');
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no warnings 'redefine';
  *{"${class}::new"} = sub ($self, @args) {
    for my $peer (grep { !_local($_) } _peers(@args)) {
      Test::Builder->new->ok(0, "a test tried to connect to $peer");
      die "Local::Hermetic: no network in tests (connecting to $peer)\n";
    }
    return $new->($self, @args);
  };
}

1;
