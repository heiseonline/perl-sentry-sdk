package Sentry::Integration::NetAmazonS3;
use Sentry::Base 'Sentry::Integration::Base';

use List::Util                                 qw(any);
use Scalar::Util                               qw(blessed);
use Sentry::DataScrubber                       ();
use Sentry::Integration::NetAmazonS3::Recorder ();
use Sentry::Scope                              ();

# Its wrappers sit between the application and Net::Amazon::S3: croak and
# confess (e.g. of the error handlers) report the application's frames, as
# without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.http.net_amazon_s3'}

use constant {
  _OPERATION_PREFIX => 'Net::Amazon::S3::Operation::',
  _COPY_SOURCE      => 'x-amz-copy-source',
};

# The names of the S3 API (as in the spans of sentry-python's boto3
# integration) of Net::Amazon::S3's operations
use constant _OPERATIONS => {
  'Buckets::List'            => 'ListBuckets',
  'Bucket::Create'           => 'CreateBucket',
  'Bucket::Delete'           => 'DeleteBucket',
  'Bucket::Location'         => 'GetBucketLocation',
  'Bucket::Acl::Fetch'       => 'GetBucketAcl',
  'Bucket::Acl::Set'         => 'PutBucketAcl',
  'Bucket::Tags::Add'        => 'PutBucketTagging',
  'Bucket::Tags::Delete'     => 'DeleteBucketTagging',
  'Objects::List'            => 'ListObjects',
  'Objects::Delete'          => 'DeleteObjects',
  'Object::Fetch'            => 'GetObject',
  'Object::Head'             => 'HeadObject',
  'Object::Add'              => 'PutObject',
  'Object::Delete'           => 'DeleteObject',
  'Object::Acl::Fetch'       => 'GetObjectAcl',
  'Object::Acl::Set'         => 'PutObjectAcl',
  'Object::Tags::Add'        => 'PutObjectTagging',
  'Object::Tags::Delete'     => 'DeleteObjectTagging',
  'Object::Restore'          => 'RestoreObject',
  'Object::Upload::Create'   => 'CreateMultipartUpload',
  'Object::Upload::Part'     => 'UploadPart',
  'Object::Upload::Parts'    => 'ListParts',
  'Object::Upload::Complete' => 'CompleteMultipartUpload',
  'Object::Upload::Abort'    => 'AbortMultipartUpload',
};

sub install ($self) {

  # Every request of both APIs, Net::Amazon::S3 with its buckets and
  # Net::Amazon::S3::Client, is an operation performed here
  $self->patch(
    'Net::Amazon::S3',
    'Net::Amazon::S3',
    '_perform_operation',
    sub ($integration, $orig, @args) {
      my ($s3, $operation, @params) = @args;
      return $orig->(@args) if @params % 2;
      my %params = @params;

      my $span_context
        = $integration->tracing
        && Sentry::Scope->get_active_span
        && Sentry::Integration::Base::guarded(
          sub { _span_context($operation, \%params) })
        or return $orig->($s3, $operation, %params);

      # The error handler decides whether a failed request dies or returns
      # false: the response is recorded before it does
      my $span;
      my $handler = $params{error_handler} // $s3->error_handler;
      $params{error_handler}
        = Sentry::Integration::NetAmazonS3::Recorder->new(
          handler     => $handler,
          on_response => sub ($response) {
            Sentry::Integration::Base::guarded(
              sub { _record($span, $response) });
          },
        );

      # The HTTP request (LWP::UserAgent's span) is a child
      return Sentry::Scope->with_scope(sub ($scope) {
        return $integration->in_span(
          $span_context,
          sub ($operation_span) {
            $span = $operation_span;
            $scope->set_span($span) if $span;
            return $orig->($s3, $operation, %params);
          },
        );
      });
    }
  );

  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Net::Amazon::S3', qw(error_handler)]);
}

sub _span_context ($operation, $params) {
  my $name = _operation_name($operation, $params);
  my $bucket
    = blessed $params->{bucket} && $params->{bucket}->can('bucket')
    ? $params->{bucket}->bucket
    : $params->{bucket};
  my $key = $params->{key};

  return {
    op          => 'http.client',
    description => "S3 $name",
    tags        => { 'aws.service_id' => 'S3', 'aws.operation_name' => $name },
    data        => {
      'aws.service_id'     => 'S3',
      'aws.operation_name' => $name,
      defined $bucket && !ref $bucket ? ('aws.s3.bucket' => $bucket) : (),
      defined $key    && !ref $key
      ? ('aws.s3.key' => Sentry::DataScrubber->from_current_client->key($key))
      : (),
    },
  };
}

sub _operation_name ($operation, $params) {
  my $short  = $operation =~ s/\A\Q${\ _OPERATION_PREFIX}\E//r;
  my $method = uc($params->{method} // '');

  return 'HeadObject' if $short eq 'Object::Fetch' && $method eq 'HEAD';
  return 'CopyObject'
    if $short eq 'Object::Add' && any { lc($_) eq _COPY_SOURCE }
    keys(($params->{headers} // {})->%*);
  return _OPERATIONS->{$short} // $short =~ s/:://gr;
}

# The request as sent, its URL without credentials and with the key masked
# like in aws.s3.key, and the status of the response
sub _record ($span, $response) {
  return if !$span;

  my $http_response = $response->http_response or return;
  my $request       = $http_response->request;
  if ($request) {
    my $scrubber = Sentry::DataScrubber->from_current_client;
    my ($url, $query) = $scrubber->url_and_query($request->uri->as_string);
    $span->set_data('http.request.method' => $request->method);
    $span->set_data('aws.request.url'     => _masked_path($scrubber, $url));
    $span->set_data('http.query'          => $scrubber->key($query))
      if defined $query && length $query;
  }

  my $status = $http_response->code;
  $span->set_http_status($status) if $status;
  return;
}

# The path segments masked like the key
sub _masked_path ($scrubber, $url) {
  my ($origin, $path) = $url =~ m{\A([^:/]+://[^/]*)(.*)\z}s or return $url;
  return $origin . $scrubber->key($path);
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetAmazonS3 - Spans for Net::Amazon::S3

=head1 DESCRIPTION

Enabled by default. Records every request of L<Net::Amazon::S3> (the
classic API with L<Net::Amazon::S3::Bucket>, and
L<Net::Amazon::S3::Client>) as span with op C<http.client>, named after
the operation of the S3 API like sentry-python's boto3 integration does:
C<S3 GetObject>, C<S3 PutObject>, C<S3 CopyObject>, C<S3 HeadObject>,
C<S3 DeleteObject>, C<S3 ListObjects>, C<S3 ListBuckets>, ... Its data are
C<aws.service_id>, C<aws.operation_name> (also as tags), C<aws.s3.bucket>,
C<aws.s3.key>, C<http.request.method>, C<aws.request.url> (without
credentials and query, which is C<http.query>) and
C<http.response.status_code>; the status follows the HTTP status (e.g.
C<not_found>, C<permission_denied>, C<internal_error>). Errors are reported
by Net::Amazon::S3's error handler as without the SDK.

Without L<Sentry::SDK/"send_default_pii">, the parts of the key that look
like ids or tokens become C<*> in C<aws.s3.key> and C<aws.request.url>, as
in the keys of cache spans. The span of the HTTP request (e.g. of
L<Sentry::Integration::LwpUserAgent>) is a child of the operation's span and
shows the URL as it is.

The trace headers that HTTP client integrations add do not break the
signatures of the requests: neither signature version 2 nor version 4
signs headers added after signing.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.net_amazon_s3>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
