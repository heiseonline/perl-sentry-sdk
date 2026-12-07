package Local::FakeServer;
use Sentry::Internal::Base -base;

use IO::Select       ();
use IO::Socket::INET ();
use POSIX            ();

# A server speaking just enough of the Redis, the memcached or the LDAP
# protocol for the clients' tests, in a child process: no real server needed.
# Values live in the child, shared by all connections.

has [qw(port _pid)];

sub redis     ($class) { $class->_start(\&_redis) }
sub memcached ($class) { $class->_start(\&_memcached) }

# Needs Net::LDAP, whose ASN.1 definitions it speaks
our ($LDAPRequest, $LDAPResponse);

sub ldap ($class) {
  require Net::LDAP::ASN;
  Net::LDAP::ASN->import(qw(LDAPRequest LDAPResponse));
  return $class->_start(\&_ldap);
}

sub address ($self) { '127.0.0.1:' . $self->port }

sub _start ($class, $handler) {
  my $server = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 5,
    ReuseAddr => 1,
  ) or die "Cannot listen: $!";

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    _serve($server, $handler);
    POSIX::_exit(0);
  }
  return $class->new(port => $server->sockport, _pid => $pid);
}

sub _serve ($server, $handler) {
  my $select = IO::Select->new($server);
  my (%buffer, %store);

  # A test that never stops the server does not leave it behind
  local $SIG{ALRM} = sub { POSIX::_exit(0) };
  alarm 60;

  while (my @ready = $select->can_read) {
    for my $handle (@ready) {
      if ($handle == $server) {
        $select->add(scalar $server->accept);
        next;
      }
      if (!sysread $handle,
        $buffer{$handle}, 65_536, length($buffer{$handle} // '')) {
        $select->remove($handle);
        delete $buffer{$handle};
        close $handle;
        next;
      }
      while (defined(my $response = $handler->(\$buffer{$handle}, \%store))) {
        syswrite $handle, $response;
      }
    }
  }
  return;
}

# RESP: requests are arrays of bulk strings
sub _redis ($buffer, $store) {
  my @command;
  pos($$buffer) = 0;
  $$buffer =~ /\G\*(\d+)\r\n/gc or return undef;
  for (1 .. $1) {
    $$buffer =~ /\G\$(\d+)\r\n/gc or return undef;
    my $length = $1;
    return undef if length($$buffer) < pos($$buffer) + $length + 2;
    push @command, substr $$buffer, pos($$buffer), $length;
    pos($$buffer) += $length + 2;
  }
  substr $$buffer, 0, pos($$buffer), '';

  my ($name, @args) = @command;
  $name = uc $name;
  my $bulk = sub ($value) {
    defined $value ? '$' . length($value) . "\r\n$value\r\n" : "\$-1\r\n";
  };
  my $values = $store->{redis} //= {};

  if ($store->{queued} && $name ne 'EXEC') {
    push $store->{queued}->@*, [$name, @args];
    return "+QUEUED\r\n";
  }
  return "-ERR injected failure\r\n" if grep { $_ eq q{cache:fail} } @args;
  return "+OK\r\n"                   if $name =~ /\A(?:SELECT|AUTH|CLIENT)\z/;
  return "+PONG\r\n"                 if $name eq 'PING';
  if ($name eq 'FLUSHDB') {
    %$values = ();
    return "+OK\r\n";
  }
  return $bulk->("redis_version:7.0.0\r\n") if $name eq 'INFO';
  return $bulk->($values->{ $args[0] })     if $name eq 'GET';

  if ($name eq 'SET' || $name eq 'SETEX' || $name eq 'PSETEX') {
    return "\$-1\r\n"
      if $name eq 'SET'
      && ($args[2] // '') eq 'NX'
      && exists $values->{ $args[0] };
    $values->{ $args[0] } = $name eq 'SET' ? $args[1] : $args[-1];
    return "+OK\r\n";
  }
  if ($name eq 'MGET') {
    return '*' . @args . "\r\n" . join '', map { $bulk->($values->{$_}) } @args;
  }
  if ($name eq 'DEL' || $name eq 'UNLINK') {
    my $deleted = grep {defined} delete $values->@{@args};
    return ":$deleted\r\n";
  }
  if ($name eq 'INCR') {
    my $value = $values->{ $args[0] } // 0;
    return "-ERR value is not an integer or out of range\r\n"
      if $value !~ /\A-?\d+\z/;
    return ':' . ($values->{ $args[0] } = $value + 1) . "\r\n";
  }
  if ($name eq 'KEYS') {
    my @keys = sort keys $values->%*;
    return '*' . @keys . "\r\n" . join '', map { $bulk->($_) } @keys;
  }
  if ($name eq 'MULTI') {
    $store->{queued} = [];
    return "+OK\r\n";
  }
  if ($name eq 'EXEC') {
    my @queued = (delete $store->{queued})->@*;
    my @replies;
    for my $queued (@queued) {
      my $request = '*' . @$queued . "\r\n" . join '',
        map { $bulk->($_) } @$queued;
      push @replies, _redis(\$request, $store);
    }
    return '*' . @replies . "\r\n" . join '', @replies;
  }
  return "-ERR unknown command '$name'\r\n";
}

# The text protocol of memcached
sub _memcached ($buffer, $store) {
  $$buffer =~ /\A([^\r\n]*)\r\n/ or return undef;
  my $line = $1;
  my ($name, @args) = split ' ', $line;
  my $values = $store->{memcached} //= {};

  if ($name =~ /\A(?:set|add|replace|append|prepend)\z/) {
    my ($key, $flags, undef, $length) = @args;
    my $start = length($line) + 2;
    return undef if length($$buffer) < $start + $length + 2;
    my $value = substr $$buffer, $start, $length;
    substr $$buffer, 0, $start + $length + 2, '';

    my $exists = exists $values->{$key};
    return "NOT_STORED\r\n"
      if ($name eq 'add' && $exists)
      || ($name ne 'add' && $name ne 'set' && !$exists);
    $values->{$key}
      = $name eq 'append'  ? [$values->{$key}[0], $values->{$key}[1] . $value]
      : $name eq 'prepend' ? [$values->{$key}[0], $value . $values->{$key}[1]]
      :                      [$flags, $value];
    return "STORED\r\n";
  }

  substr $$buffer, 0, length($line) + 2, '';
  if ($name eq 'get' || $name eq 'gets') {
    return join(
      '',
      map {
        "VALUE $_ $values->{$_}[0] @{[length $values->{$_}[1]]}\r\n$values->{$_}[1]\r\n"
      } grep { exists $values->{$_} } @args
    ) . "END\r\n";
  }
  if ($name eq 'incr' || $name eq 'decr') {
    my ($key, $by) = @args;
    return "NOT_FOUND\r\n" if !exists $values->{$key};
    $values->{$key}[1] += $name eq 'incr' ? $by : -$by;
    return "$values->{$key}[1]\r\n";
  }
  if ($name eq 'delete') {
    return delete $values->{ $args[0] } ? "DELETED\r\n" : "NOT_FOUND\r\n";
  }
  if ($name eq 'flush_all') {
    %$values = ();
    return "OK\r\n";
  }
  return "ERROR\r\n";
}

# LDAP: binds succeed but with the password "wrong", searches find one
# entry, compare is true, all else succeeds
my %LDAP_RESPONSE = (
  modifyRequest  => 'modifyResponse',
  addRequest     => 'addResponse',
  delRequest     => 'delResponse',
  modDNRequest   => 'modDNResponse',
  compareRequest => 'compareResponse',
);
use constant {
  _LDAP_COMPARE_TRUE        => 6,
  _LDAP_INVALID_CREDENTIALS => 49,
  _BER_LONG_LENGTH          => 0x80,
};

sub _ldap ($buffer, $store) {
  my $length  = _ber_length($$buffer) // return undef;
  my $request = $LDAPRequest->decode(substr $$buffer, 0, $length, '');
  my $id      = $request->{messageID};
  my $respond = sub (%op) {
    $LDAPResponse->encode(messageID => $id, protocolOp => \%op);
  };
  my %ok = (resultCode => 0, matchedDN => '', errorMessage => '');

  if (my $bind = $request->{bindRequest}) {
    my $wrong = ($bind->{authentication}{simple} // '') eq 'wrong';
    return $respond->(bindResponse =>
        { %ok, $wrong ? (resultCode => _LDAP_INVALID_CREDENTIALS) : () });
  }
  if ($request->{searchRequest}) {
    return $respond->(
      searchResEntry => {
        objectName => 'uid=jane,ou=people,dc=example,dc=com',
        attributes => [{ type => 'cn', vals => ['Jane'] }],
      }
    ) . $respond->(searchResDone => \%ok);
  }
  my ($type) = grep { $request->{$_} } sort keys %LDAP_RESPONSE;
  return '' if !$type;
  return $respond->(
    $LDAP_RESPONSE{$type} => {
      %ok, $type eq 'compareRequest' ? (resultCode => _LDAP_COMPARE_TRUE) : ()
    }
  );
}

# The length of the BER element at the start, if complete
sub _ber_length ($bytes) {
  return undef if length $bytes < 2;
  my $first = ord substr $bytes, 1, 1;
  my ($header, $content) = (2, $first);
  if ($first & _BER_LONG_LENGTH) {
    my $octets = $first & ~_BER_LONG_LENGTH;
    return undef if length $bytes < 2 + $octets;
    $header  = 2 + $octets;
    $content = 0;
    $content = $content * 256 + ord substr $bytes, 2 + $_, 1
      for 0 .. $octets - 1;
  }
  return length $bytes >= $header + $content ? $header + $content : undef;
}

sub DESTROY ($self) {
  return if !$self->_pid;
  kill 'TERM', $self->_pid;
  waitpid $self->_pid, 0;
  return;
}

1;
