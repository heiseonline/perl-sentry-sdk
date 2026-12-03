package Sentry::Web::RequestData::ModPerl;
use Sentry::Base 'Sentry::Web::RequestData';

# An Apache2::RequestRec. It must not be used once the request has ended:
# its memory belongs to the request's pool, so it is let go (see detach).
has r => undef;

sub method ($self) {
  return $self->_r->method;
}

# The path as the client sent it, without query string
sub url ($self) {
  my $r      = $self->_r;
  my ($path) = split /\?/, $r->unparsed_uri // '/', 2;
  return $r->construct_url($path);
}

sub query_params ($self) {
  my %params;
  for my $pair (split /[&;]/, $self->_r->args // '') {
    my ($name, $value) = map { _decode($_) } split /=/, $pair, 2;
    next if !length $name;
    _add(\%params, $name, $value // '');
  }
  return \%params;
}

sub headers ($self) {
  my %headers;
  $self->_r->headers_in->do(
    sub ($name, $value) {
      _add(\%headers, $name, $value);
      return 1;
    }
  );
  return \%headers;
}

sub cookies ($self) {
  my %cookies;
  for
    my $cookie (split /\s*[;,]\s*/, $self->_r->headers_in->get('Cookie') // '')
  {
    my ($name, $value) = split /=/, $cookie, 2;
    _add(\%cookies, $name, $value // '') if defined $name && length $name;
  }
  return \%cookies;
}

sub env ($self) {
  my $r          = $self->_r;
  my $connection = $r->connection;
  return {
    SERVER_NAME => $r->get_server_name,
    SERVER_PORT => $r->get_server_port,
    REMOTE_ADDR => $connection->can('client_ip')
    ? $connection->client_ip
    : $connection->remote_ip,
  };
}

# Called once the transaction is finished. Events captured afterwards get no
# request data rather than touching freed memory.
sub detach ($self) {
  $self->r(undef);
  return $self;
}

sub _r ($self) {
  return $self->r // die "the request has ended\n";
}

sub _decode ($string) {
  return $string =~ tr/+/ /r =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ger;
}

# Repeated names become lists, like those of CGI and Mojolicious
sub _add ($hash, $name, $value) {
  if (!exists $hash->{$name}) {
    $hash->{$name} = $value;
  } elsif (ref $hash->{$name} eq 'ARRAY') {
    push $hash->{$name}->@*, $value;
  } else {
    $hash->{$name} = [$hash->{$name}, $value];
  }
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Web::RequestData::ModPerl - Internal: request data of a mod_perl request

=head1 DESCRIPTION

Internal, see L<Sentry::Web::RequestData>. Reads an
L<Apache2::RequestRec>: method, URL, query string, headers and cookies.
Like sentry-python's WSGI integration it never reads the body, which
belongs to the application's handler.

=cut
