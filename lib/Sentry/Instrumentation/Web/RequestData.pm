package Sentry::Instrumentation::Web::RequestData;
use Sentry::Internal::Base -base;

use Sentry::Internal::Attributes qw(request_attributes);
use Sentry::DataScrubber         ();
use Sentry::Internal::Logger     qw(logger);
use Sentry::Internal::Try        qw(try_catch);
use Sentry::Internal::Text       qw(trim);
use Sentry::Internal::Value      qw(without_empty);

# Headers root spans carry: enough to tell requests apart, nothing about
# the user
use constant _SPAN_HEADERS => {
  map { ($_ => 1) }
    qw(accept content-length content-type host referer user-agent
    x-request-id)
};

# Cookie name the scrubber must treat as credential (e.g. the session
# cookie of a framework, whatever the application calls it)
has session_cookie => (is => 'rw');

# Of errors: collecting parses and scrubs the body. Most requests send no
# error, so it happens on demand, once. A failure costs the request data,
# not the event. Scrubbed by $options (a Sentry::Options), those of the
# first call.
sub full ($self, $options) {
  return $self->{_full} //= $self->_collect(
    $options,
    sub ($scrubber) {
      return {
        $self->_basic($scrubber)->%*,
        data => $self->body($scrubber),
        # Parsed only if sent
        cookies => $scrubber->send_default_pii
        ? $scrubber->cookies($self->cookies)
        : undef,
        env => $scrubber->env($self->env),
      };
    }
  );
}

# Of root spans: what describes the request. Most requests send just their
# spans, so most never have their body parsed.
sub reduced ($self, $options) {
  return $self->{_reduced} //= $self->_collect(
    $options,
    sub ($scrubber) {
      my $basic   = $self->_basic($scrubber);
      my $headers = $basic->{headers};
      return {
        $basic->%*,
        headers => {
          map  { ($_ => $headers->{$_}) }
          grep { _SPAN_HEADERS->{ lc $_ } } keys $headers->%*
        },
      };
    }
  );
}

# What its root span starts with (the reduced request as attributes), so
# that ignore_spans and traces_sampler see it
sub span_attributes ($self, $options) {
  return $self->{_span_attributes}
    //= request_attributes($self->reduced($options));
}

sub _basic ($self, $scrubber) {
  return $self->{_basic} //= {
    url          => $scrubber->url($self->url),
    method       => $self->method,
    query_string => $scrubber->query_params($self->query_params),
    headers      => $scrubber->headers($self->normalized_headers),
  };
}

# Header names in their usual case (User-Agent), whatever case the client
# sent (HTTP/2: lowercase only).
# Names differing in case only become one list, in the order of the names.
sub normalized_headers ($self) {
  return $self->{_normalized_headers} //= $self->_normalize_headers;
}

sub _normalize_headers ($self) {
  my $headers = $self->headers;
  my %normalized;
  for my $name (sort keys $headers->%*) {
    my $value = $headers->{$name};
    _add(\%normalized, _header_name($name), $_)
      for ref $value eq 'ARRAY' ? $value->@* : $value;
  }
  return \%normalized;
}

sub _header_name ($name) {
  return join '-', map { ucfirst lc } split /-/, $name, -1;
}

sub _collect ($self, $options, $build) {
  return try_catch(
    sub {
      without_empty($build->(Sentry::DataScrubber->of_options(
        $options, grep {defined} $self->session_cookie
      )));
    },
    sub ($error) {
      logger->error("Sentry::SDK failed to collect the request data: $error");
      return {};
    }
  );
}

# The id a proxy or load balancer gave the request (X-Request-ID), which
# links the event to the logs of the request
sub request_id ($self) {
  my $id = $self->normalized_headers->{'X-Request-Id'};
  return ref $id eq 'ARRAY' ? $id->[0] : $id;
}

# HTTP_CONTENT_TYPE and HTTP_CONTENT_LENGTH would clash with the real ones
use constant _CGI_HEADER =>
  qr/\A(?|HTTP_(?!CONTENT_(?:TYPE|LENGTH)\z)(\w+)|(CONTENT_(?:TYPE|LENGTH)))\z/;

# For subclasses: the headers of a CGI environment, named as in HTTP
# (HTTP_USER_AGENT becomes User-Agent). An empty CONTENT_TYPE or
# CONTENT_LENGTH is none (RFC 3875, 4.1.2 and 4.1.3): servers set them so
# for requests without body.
sub cgi_headers ($class, $environment) {
  my %headers;
  for my $variable (keys $environment->%*) {
    my ($name) = $variable =~ _CGI_HEADER or next;
    my $value = $environment->{$variable};
    next if !defined $value || ($variable =~ /\ACONTENT_/ && $value eq '');
    $headers{ _header_name($name =~ tr/_/-/r) } = $value;
  }
  return \%headers;
}

# For subclasses: a query string or Cookie header as hash. Repeated names
# become lists, like those of CGI and Mojolicious.
sub parse_query ($class, $query) {
  my %params;
  for my $pair (split /[&;]/, $query // '') {
    my ($name, $value) = map { _decode($_) } split /=/, $pair, 2;
    _add(\%params, $name, $value // '') if length $name;
  }
  return \%params;
}

# A cookie without "=" (or with an empty name) has a value, but no name
# (RFC 6265bis): it comes under the empty name, which the scrubber filters
sub parse_cookies ($class, $header) {
  my %cookies;
  # split and trim: a split at /\s*;\s*/ is quadratic on inner spaces
  for my $cookie (map { trim($_) } split /;/, $header // '') {
    next if !length $cookie;
    my ($name, $value) = split /=/, $cookie, 2;
    if    (!defined $value) { _add(\%cookies, '',    $name) }
    elsif (length $name)    { _add(\%cookies, $name, $value) }
    else                    { _add(\%cookies, '',    $value) }
  }
  return \%cookies;
}

# Browsers encode UTF-8; other bytes stay as they are
sub _decode ($string) {
  my $decoded = $string =~ tr/+/ /r =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ger;
  utf8::decode($decoded);
  return $decoded;
}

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

# What subclasses provide. The URL is absolute, without query string.

sub method ($self) { die ref($self) . ' must implement method' }
sub url    ($self) { die ref($self) . ' must implement url' }

# The query string as sent, undef without one
sub query_string ($self) { return undef }

# Hashes of name => value, or => [values] for repeated names; header names
# in any case
sub query_params ($self) { return {} }
sub headers      ($self) { return {} }
sub cookies      ($self) { return {} }

# Returns the scrubbed body, or undef: form parameters and JSON only,
# never raw bodies.
sub body ($self, $scrubber) { return undef }

# Only SERVER_NAME, SERVER_PORT and (with send_default_pii) REMOTE_ADDR are
# sent, see Sentry::DataScrubber
sub env ($self) { return {} }

# Whether the request data stays valid when that of a framework adopting the
# request does not (see Sentry::Instrumentation::Web::Request/begin)
sub outlives_frameworks ($self) { return 0 }

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData - The request data of events

=head1 SYNOPSIS

  package My::RequestData;
  use parent 'Sentry::Instrumentation::Web::RequestData';
  use feature 'signatures';
  no warnings 'experimental::signatures';

  sub req ($self)    { $self->{req} }    # from new(req => $req)
  sub method ($self) { $self->req->method }
  sub url ($self)    { $self->req->url_without_query }

  # The request served, see Sentry::Instrumentation::Web::Request
  my $request = Sentry::Instrumentation::Web::Request->begin(
    data => My::RequestData->new(req => $req), name => "GET $path");

=head1 DESCRIPTION

Turns a request of a web framework or server into the C<request>
of Sentry events, scrubbed by L<Sentry::DataScrubber>. Subclasses read the
request (C<method>, C<url>, C<query_params>, C<headers>, C<cookies>, C<body>,
C<env>); this class scrubs the data and collects it only when an event needs
it.

Errors get all of it, root spans only method, URL, query string and a
few headers (see L</"full, reduced">, L</span_attributes>). C<query_string> is the query string
as sent, for L<Sentry::SDK/"traces_sampler">.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 normalized_headers

The headers named as in HTTP (C<User-Agent>); names differing in case only
become one list, in the order of the names.

=head2 request_id

The value of the C<X-Request-ID> header, if any.

=head2 cgi_headers

  my $headers = $class->cgi_headers(\%ENV);

For subclasses: the headers of a CGI environment (C<HTTP_*>,
C<CONTENT_TYPE>, C<CONTENT_LENGTH>), named as in HTTP (C<User-Agent>).

=head2 parse_query, parse_cookies

  my $params  = $class->parse_query('a=1&a=2&b=%20');
  my $cookies = $class->parse_cookies('a=1; b=2');

For subclasses: hashes of a query string or Cookie header, repeated names
as lists. A cookie without C<=> is a value without name (RFC 6265bis): it
comes under the empty name, whose values L<Sentry::DataScrubber/"cookies">
filters.

=head2 full, reduced

  my $request = $data->full($client->get_options);

The request data, collected once, scrubbed under the options given (see
L<Sentry::DataScrubber/"of_options">). C<{}> if collecting it failed.

=head2 span_attributes

  my $attributes = $data->span_attributes($options);

The reduced request data as attributes of a span (C<url.full>,
C<url.path>, C<http.request.method>, C<< http.request.header.<name> >> ...),
which the root span of the request starts with.

=cut
