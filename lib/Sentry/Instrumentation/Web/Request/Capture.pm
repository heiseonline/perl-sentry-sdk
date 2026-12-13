package Sentry::Instrumentation::Web::Request::Capture;
use Sentry::Internal::Base -base;

use Sentry::Instrumentation::Web::RequestData::Adopted ();
use Sentry::Internal::Attributes                       qw(header_attributes);
use Sentry::Internal::Logger                           qw(logger);
use Sentry::Internal::Text                             qw(trim);
use Sentry::Internal::Try                              qw(try_catch);
use Sentry::Internal::URL                              ();
use Sentry::Internal::Value                            qw(without_empty);

# What the SDK reads of a request served: its
# Sentry::Instrumentation::Web::RequestData, if the adapter has one. Reading
# a request must never break serving it: a failure is logged, and the
# request is read as if it lacked what failed.

has data => (is => 'ro');

# Of the data of a request beginning: blessed, not checked by new, as
# every request makes one
sub of ($class, $data) {
  return bless { data => $data }, $class;
}

# The data of an adapter inside another one: frameworks parse the body,
# which servers leave to them, and may know more of the request (e.g.
# proxy headers they trust). Where the server's view outlives the
# framework's, the server describes the request, with the framework's
# body. Returns the capture of the request from now on, which keeps what
# was judged of the request once (is_localhost).
sub adopting ($self, $framework) {
  my $data
    = $self->is_replaced_by_frameworks
    ? $framework
    : Sentry::Instrumentation::Web::RequestData::Adopted->new(
      server    => $self->data,
      framework => $framework
    );
  return
    ref($self)->new(data => $data, _is_localhost => $self->{_is_localhost});
}

# Whether the description of the request changes with adopting: not where
# the server's view outlives the framework's
sub is_replaced_by_frameworks ($self) {
  my $data = $self->data;
  return !($data && $data->outlives_frameworks);
}

sub method ($self) {
  my $data = $self->data or return '';
  return uc(try_catch(sub { $data->method }, sub ($) {undef}) // '');
}

sub headers ($self) {
  my $data = $self->data or return {};
  return try_catch(
    sub { $data->normalized_headers },
    sub ($error) {
      logger->error("Sentry::SDK failed to read the request headers: $error");
      return {};
    }
  );
}

# The id its events are tagged with, if it has one. Dies if reading it
# fails: the caller guards tagging as a whole.
sub request_id ($self) {
  my $data = $self->data or return undef;
  return $data->request_id;
}

# What its root span starts with, scrubbed. Read only for root spans that
# may be recorded: reading and scrubbing the request costs.
# https://develop.sentry.dev/sdk/telemetry/spans/#attributes-at-span-start
sub span_attributes ($self, $options) {
  my $data = $self->data;
  return {} if !$data || !$options->is_tracing_enabled;
  return try_catch(
    sub { $data->span_attributes($options) },
    sub ($error) {
      logger->error(
        "Sentry::SDK failed to read the request for its span: $error");
      return {};
    }
  );
}

# For traces_sampler, which may sample by any header: the request as span
# attributes over the scrubbed ones the span starts with. Unscrubbed: it
# stays in the process. Only made for a sampler, as reading the request
# costs. Spec: telemetry/traces/#sampling-context
sub sampling_context ($self, $options) {
  my $data = $self->data;
  return undef if !$data || !$options->traces_sampler;
  return try_catch(
    sub {
      my $url = $data->url;
      return without_empty({
        'url.full'            => defined $url ? "$url" : undef,
        'url.query'           => $data->query_string,
        'http.request.method' => $data->method,
        header_attributes($self->headers),
      });
    },
    sub ($error) {
      logger->error(
        "Sentry::SDK failed to read the request for traces_sampler: $error");
      return undef;
    }
  );
}

# sentry.is_localhost of logs, metrics and spans, the request judged as by
# Relay's localhost filter
# (https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes): the
# client's address, the URL's host, the host asked for. A proxy's headers
# come first: one on the same host connects from and to 127.0.0.1, so a
# client it passes on is no local one, whatever the URL says. Once per
# request.
use constant _LOCAL_IPS   => { map { ($_ => 1) } qw(127.0.0.1 ::1) };
use constant _LOCAL_HOSTS => { map { ($_ => 1) } qw(127.0.0.1 localhost) };

has _is_localhost => (is => 'ro');

sub is_localhost ($self) {
  return $self->{_is_localhost} //= try_catch(
    sub { _is_local($self->data) },
    sub ($error) {
      logger->error("Sentry::SDK failed to read the request: $error");
      return !!0;
    }
  );
}

sub _is_local ($data) {
  return !!0 if !$data;
  my $headers = $data->normalized_headers;
  my $first   = sub ($name) {
    my $value = $headers->{$name};
    return ref $value eq 'ARRAY' ? $value->[0] : $value;
  };

  my ($forwarded) = split /,/, $first->('X-Forwarded-For') // '';
  my $proxied     = length trim($forwarded // '');
  my $client      = $proxied ? $forwarded : $first->('X-Real-Ip')
    // ($data->env // {})->{REMOTE_ADDR};
  return !!1 if defined $client && _LOCAL_IPS->{ trim($client) =~ tr/[]//dr };
  return !!0 if $proxied;

  my $asked = $first->('X-Forwarded-Host');
  return _is_local_host_header($asked) if defined $asked;

  my $url = $data->url;
  my $host
    = defined $url ? lc(Sentry::Internal::URL->parse("$url")->host // '') : '';
  return !!1
    if _LOCAL_HOSTS->{$host} || $host =~ /\.(?:localhost|127\.0\.0\.1)\z/;
  my $header = $first->('Host');
  return defined $header && _is_local_host_header($header);
}

# Compared without port, as Relay compares the Host header
sub _is_local_host_header ($value) {
  my ($name) = $value =~ /\A\[/ ? $value =~ /\A\[([^\]]*)/ : split /:/, $value;
  return !!(defined $name && _LOCAL_HOSTS->{ lc $name });
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::Request::Capture - Internal: what the SDK reads of a request

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
part of L<Sentry::Instrumentation::Web::Request> reading the request
served through its L<Sentry::Instrumentation::Web::RequestData>: method,
headers, request id, the attributes of its root span, the sampling
context of C<traces_sampler>, whether it is from localhost. Reading
never dies but for C<request_id>: failures are logged.

=head1 METHODS

=head2 of

  my $capture = Sentry::Instrumentation::Web::Request::Capture->of($data);

=head2 data

The request data, if any.

=head2 adopting

  my $capture = $capture->adopting($framework_data);

The capture of the request once a framework adopts it: the framework's
data, or where the server's view outlives the framework's, the server's
with the framework's body (see
L<Sentry::Instrumentation::Web::RequestData::Adopted>).

=head2 is_replaced_by_frameworks

Whether a framework adopting the request describes it from then on.

=head2 method, headers, request_id, span_attributes, sampling_context, is_localhost

See L<Sentry::Instrumentation::Web::Request/"is_localhost"> for the last.

=cut
