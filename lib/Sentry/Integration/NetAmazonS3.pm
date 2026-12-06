package Sentry::Integration::NetAmazonS3;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use List::Util                                           qw(any);
use Scalar::Util                                         qw(blessed);
use Sentry::Instrumentation                              qw(guarded);
use Sentry::Internal::Integration::NetAmazonS3::Recorder ();

# Its wrappers sit between the application and Net::Amazon::S3: croak and
# confess (e.g. of the error handlers) report the application's frames, as
# without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.object.net_amazon_s3'}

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

# https://develop.sentry.dev/sdk/telemetry/traces/span-operations/: the ops
# of object storage. Operations it names no op for (on buckets, ACLs,
# tags) have the category alone.
use constant _OPS => {
  GetObject               => 'object.get',
  HeadObject              => 'object.head',
  PutObject               => 'object.put',
  CopyObject              => 'object.copy',
  DeleteObject            => 'object.delete',
  DeleteObjects           => 'object.delete',
  ListObjects             => 'object.list',
  ListBuckets             => 'object.list',
  RestoreObject           => 'object.restore',
  ListParts               => 'object.list_parts',
  UploadPart              => 'object.upload_part',
  CreateMultipartUpload   => 'object.multipart_upload.create',
  CompleteMultipartUpload => 'object.multipart_upload.complete',
  AbortMultipartUpload    => 'object.multipart_upload.abort',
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

      my $instrumentation = $integration->instrumentation;
      my $parent          = $instrumentation->parent_span;
      my $span_context
        = $parent
        && guarded(sub { $integration->_span_context($operation, \%params) })
        or return $orig->($s3, $operation, %params);

      # The error handler decides whether a failed request dies or returns
      # false: the response is recorded before it does
      my $span;
      my $handler = $params{error_handler} // $s3->error_handler;
      $params{error_handler}
        = Sentry::Internal::Integration::NetAmazonS3::Recorder->new(
          handler     => $handler,
          on_response => sub ($response) {
            guarded(sub { $integration->_record($span, $response) });
          },
        );

      # The HTTP request (LWP::UserAgent's span) is a child
      return $instrumentation->in_active_child_span(
        $parent,
        $span_context,
        sub ($operation_span) {
          $span = $operation_span;
          return $orig->($s3, $operation, %params);
        },
      );
    }
  );

  return;
}

sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Net::Amazon::S3', qw(error_handler)]);
}

sub _span_context ($self, $operation, $params) {
  my $name = _operation_name($operation, $params);
  my $bucket
    = blessed $params->{bucket} && $params->{bucket}->can('bucket')
    ? $params->{bucket}->bucket
    : $params->{bucket};
  my $key = $params->{key};

  return {
    op          => _OPS->{$name} // 'object',
    description => "S3 $name",
    data        => {
      'rpc.system.name' => 'aws-api',
      'rpc.service'     => 'S3',
      'rpc.method'      => $name,
      defined $bucket && !ref $bucket ? ('aws.s3.bucket' => $bucket) : (),
      defined $key    && !ref $key
      ? ('aws.s3.key' => $self->instrumentation->scrubber->key($key))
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
sub _record ($self, $span, $response) {
  return if !$span;

  my $http_response = $response->http_response or return;
  my $request       = $http_response->request;
  if ($request) {
    my $instrumentation = $self->instrumentation;
    my $scrubber        = $instrumentation->scrubber;
    my ($url, $query) = $scrubber->url_and_query($request->uri->as_string);
    $instrumentation->set_attributes(
      $span,
      {
        'http.request.method' => $request->method,
        'url.full'            => _masked_path($scrubber, $url),
        defined $query
          && length $query ? ('http.query' => $scrubber->key($query)) : (),
      }
    );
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

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetAmazonS3 - Spans for Net::Amazon::S3

=head1 DESCRIPTION

Enabled by default. Records every request of L<Net::Amazon::S3> (the
classic API with L<Net::Amazon::S3::Bucket>, and
L<Net::Amazon::S3::Client>) as span with an op of object storage
(C<object.get>, C<object.put>, C<object.copy>, C<object.head>,
C<object.delete>, C<object.list>, the multipart uploads, and C<object> for
the operations on buckets, ACLs and tags), named after the operation of
the S3 API: C<S3 GetObject>, C<S3 PutObject>, C<S3 CopyObject>, C<S3
HeadObject>, C<S3 DeleteObject>, C<S3 ListObjects>, C<S3 ListBuckets>, ...
Its attributes are C<rpc.system.name> (C<aws-api>), C<rpc.service>
(C<S3>), C<rpc.method> (the operation), C<aws.s3.bucket>, C<aws.s3.key>,
C<http.request.method>, C<url.full> (without credentials and query, which
is C<http.query>) and
C<http.response.status_code>; the status is C<error> for HTTP statuses
from 400 on. Errors are reported
by Net::Amazon::S3's error handler as without the SDK.

Without L<Sentry::SDK/"send_default_pii">, the parts of the key that look
like ids or tokens become C<*> in C<aws.s3.key> and C<url.full>, as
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

The spans of this integration have the origin C<auto.object.net_amazon_s3>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
