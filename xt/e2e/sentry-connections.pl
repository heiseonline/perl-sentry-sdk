# Prints, per process of the container, the TCP sockets it holds to the
# Sentry of SENTRY_DSN, established or closed by Sentry and not yet by the
# process (CLOSE_WAIT): "pid count command". Reads /proc, as the images
# have neither ss nor netstat.
use strict;
use warnings;
use Socket qw(
  AF_INET AF_INET6 NI_NUMERICHOST SOCK_STREAM getaddrinfo getnameinfo inet_ntop
);

my ($host, $port) =
  $ENV{SENTRY_DSN} =~ m{\Ahttps?://[^@/]+@([^:/]+)(?::(\d+))?} or
  die "SENTRY_DSN has no host\n";
$port //= $ENV{SENTRY_DSN} =~ /\Ahttps:/ ? 443 : 80;

my ($error, @addresses) = getaddrinfo($host, $port, {
  socktype => SOCK_STREAM,
});
die "$host: $error\n" if $error;
my %sentry =
  map { ((getnameinfo($_->{addr}, NI_NUMERICHOST))[1] => 1) } @addresses;

# inode => 1 of the sockets connected to Sentry
my %inode;
for my $file (qw(/proc/net/tcp /proc/net/tcp6)) {
  open my $fh, '<', $file or next;
  <$fh>;
  while (<$fh>) {
    my (undef, undef, $remote, $state, @rest) = split ' ';
    next if $state ne '01' && $state ne '08'; # ESTABLISHED, CLOSE_WAIT
    my ($address, $remote_port) = split /:/, $remote;
    next if hex $remote_port != $port;
    $inode{$rest[5]} = 1 if $sentry{address($address)};
  }
}

for my $dir (glob '/proc/[0-9]*') {
  my ($pid) = $dir =~ m{(\d+)\z};
  my $count = grep {
    (readlink($_) // '') =~ /\Asocket:\[(\d+)\]\z/ && $inode{$1}
  } glob "$dir/fd/*";
  next if !$count;
  open my $fh, '<', "$dir/cmdline" or next;
  my $command = join ' ',
    split /\0/,
      do {
        local $/;
        <$fh>;
      } // '';
  print "$pid $count $command\n";
}

# The address of /proc/net/tcp: in hex, each 32-bit word in host byte order
sub address {
  my ($hex) = @_;
  my $bytes = pack 'V*', map { hex } $hex =~ /(.{8})/g;
  my $family = length $bytes == 4 ? AF_INET : AF_INET6;
  my $address = inet_ntop($family, $bytes);
  # An IPv4 address mapped into IPv6, as Sentry's addresses list it
  $address =~ s/\A::ffff:(?=\d+\.)//;
  return $address;
}
