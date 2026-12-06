package Sentry::Integration::Elasticsearch;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use Scalar::Util                   qw(blessed);
use Sentry::Scope                  ();
use Sentry::Internal::Parameterize qw(parameterize_segment);

# Its wrappers sit between the application and Elasticsearch: croak of the
# client reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.db.elasticsearch'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

# The connection classes of Search::Elasticsearch: each request to a node,
# also each retry on another node, passes their perform_request
use constant _CONNECTIONS => map {"Search::Elasticsearch::Cxn::$_"}
  qw(HTTPTiny LWP NetCurl Hijk);

sub install ($self) {
  for my $class (_CONNECTIONS) {
    $self->patch(
      $class, $class,
      'perform_request',
      sub ($integration, $orig, $cxn, $params, @args) {
        return $integration->_request($cxn, $params,
          sub { $orig->($cxn, $params, @args) });
      }
    );
  }
  return;
}

sub _request ($self, $cxn, $params, $code) {
  my $request = guarded(sub { $self->_describe($cxn, $params) })
    or return $code->();

  return $self->instrumentation->in_span(
    $request,
    sub ($span) { $code->() },
    sub ($span, $error, $status = undef, @) {

      # Status codes of failed requests are only in the error
      $status = $error->{vars}{status_code}
        if blessed $error && ref $error->{vars} eq 'HASH';
      $span->set_http_status($status)
        if $span && defined $status && $status =~ /\A\d+\z/;
      $self->instrumentation->add_query_source($span);
      $self->instrumentation->add_breadcrumb({
        type     => 'query',
        category => 'elasticsearch',
        message  => $request->{description},
        data     => { $request->{data}->%* },
      })
        if $self->breadcrumbs;
    }
  );
}

# APIs whose next segment is a document id, which may be anything (a user
# name, a mail address)
my %BEFORE_ID
  = map { ($_ => 1) } qw(_create _doc _explain _source _termvectors _update);

sub _without_ids (@path) {
  return map {
    $_ > 0 && $BEFORE_ID{ $path[$_ - 1] }
      ? '*'
      : parameterize_segment($path[$_])
  } 0 .. $#path;
}

# The method and path of the request, the endpoint. The body (the query)
# is left out: it holds the values searched for. In the name, document ids
# and path segments that look like ids become "*", as server-side
# scrubbing does not read names; with send_default_pii, url.path keeps
# them.
sub _describe ($self, $cxn, $params) {
  my $method = uc($params->{method} // 'GET');
  my $path   = $params->{path} // '';
  my @path   = grep {length} split m{/}, $path;
  my @masked = _without_ids(@path);
  my $pii    = Sentry::Scope->get_client->get_options->{send_default_pii};
  @path = @masked if !$pii;

  my ($operation) = map {s/\A_//r} grep {/\A_\w/} @path;
  my $index = @path && $path[0] !~ /\A_/ ? $path[0] : undef;
  my ($host, $port) = map { $cxn->can($_) ? $cxn->$_ : undef } qw(host port);

  return {
    op          => 'db',
    description => "$method /" . join('/', @masked),
    data        => {
      'db.system.name'      => 'elasticsearch',
      'http.request.method' => $method,
      $pii               ? ('url.path'           => $path)              : (),
      defined $operation ? ('db.operation.name'  => $operation)         : (),
      defined $index     ? ('db.collection.name' => $index)             : (),
      defined $host      ? ('server.address'     => $host)              : (),
      defined $port && $port =~ /\A\d+\z/ ? ('server.port' => 0+ $port) : (),
    },
  };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Elasticsearch - Spans and breadcrumbs for Search::Elasticsearch requests

=head1 DESCRIPTION

Enabled by default. Records every request of L<Search::Elasticsearch> to a
node as span (op C<db>) and breadcrumb (category C<elasticsearch>),
named after the method and path, e.g. C<GET /articles/_search>; a retry on
another node is a span of its own. The body, the query, is never recorded,
as it holds the values searched for. In the name, document ids and path
segments that look like ids are replaced by C<*>, as span names are not
scrubbed on the server (see
L<https://develop.sentry.dev/sdk/foundations/data-scrubbing/#fields-without-server-side-scrubbing>);
with L<Sentry::SDK/"send_default_pii">, the attribute C<url.path> keeps
the path as it is. Spans carry the attributes C<db.system.name>
(C<elasticsearch>), C<db.operation.name> (the API of the path, e.g. C<search>,
C<doc>, C<bulk>), C<db.collection.name> (the index), C<server.address>,
C<server.port>, C<http.request.method> and C<http.response.status_code>.
Responses with a status from 400 on and requests failing without response
give the span the status C<error>.

Requests through the connection classes C<HTTPTiny> (the default), C<LWP>,
C<NetCurl> and C<Hijk> are recorded; the asynchronous client
(L<Search::Elasticsearch::Async>) is not.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.elasticsearch>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
