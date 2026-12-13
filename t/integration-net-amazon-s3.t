use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::HttpServer;
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::LwpUserAgent;
use Sentry::Integration::NetAmazonS3;
use Sentry::Scope;
use Sentry::Transport::Memory;

plan skip_all => 'Net::Amazon::S3 not installed' if !eval {
  require Net::Amazon::S3;
  require Net::Amazon::S3::Client;
  1;
};

my $integration;

my $init = sub (%options) {
  fresh_scopes();
  $integration = Sentry::Integration::NetAmazonS3->new;
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(options => {
      integrations => [$integration, Sentry::Integration::LwpUserAgent->new],
      traces_sample_rate => 1,
      transport => Sentry::Transport::Memory->new,
      %options,
    }),
  );
};
$init->();
$_->new->setup_once
  for qw(Sentry::Integration::NetAmazonS3 Sentry::Integration::LwpUserAgent);

sub response($status, $body = '', $type = 'text/plain') {
  return join "\r\n",
    "HTTP/1.1 $status",
    'Connection: close',
    'ETag: "1"',
    "Content-Type: $type",
    'Content-Length: ' . length $body,
    '',
    $body;
}

sub error_response($status, $code) {
  return response(
    $status,
    "<?xml version=\"1.0\"?>\n<Error><Code>$code</Code>" .
      '<Message>Failed</Message><RequestId>1</RequestId></Error>',
    'application/xml',
  );
}

sub s3($server, %options) {
  return Net::Amazon::S3->new(
    aws_access_key_id => 'AKIDEXAMPLE',
    aws_secret_access_key => 'secret',
    host => '127.0.0.1:' . $server->port,
    secure => 0,
    use_virtual_host => 0,
    %options,
  );
}

# The spans of a span, in the order they ended
sub children($span, $spans = sent_spans()) {
  my $id = "@{[ ref $span ? $span->span_id : $span ]}";
  return grep { ($_->{parent_span_id} // '') eq $id } $spans->@*;
}

# Spans as [op, name, attributes, status, [children as [op, status]]]
sub spans($span) {
  my $spans = sent_spans();
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        [
          map { [$_->{attributes}{'sentry.op'}, $_->{status}] } children(
            $_->{span_id},
            $spans,
          ),
        ],
      ]
    } children($span, $spans),
  ];
}

sub in_root_span($code) {
  my $root = start_root_span();
  $code->();
  return $root;
}

my $data = sub ($operation, $method, $path, $status, %more) {
  return {
    'rpc.system.name' => 'aws-api',
    'rpc.service' => 'S3',
    'rpc.method' => $operation,
    'aws.s3.bucket' => 'photos',
    'http.request.method' => $method,
    'http.response.status_code' => $status,
    %more,
  };
};

describe 'Net::Amazon::S3' => sub {
  before each => sub { $init->() };

  # The results of the operations as without the SDK
  my $operations = sub () {
    my $server = Local::HttpServer->start(
      response('200 OK', 'content'),
      error_response('404 Not Found', 'NoSuchKey'),
      response('200 OK'),
      response(
        '200 OK',
        '<CopyObjectResult></CopyObjectResult>',
        'application/xml',
      ),
      error_response('403 Forbidden', 'AccessDenied'),
    );
    my $s3 = s3($server);
    my $bucket = $s3->bucket('photos');
    my @results;
    push @results, [
      $bucket->get_key('users/12345/avatar.png')->{value},
      $bucket->head_key('missing'),
      $s3->err,
      $bucket->add_key('notes.txt', 'text'),
      $bucket->copy_key('copy.txt', '/photos/notes.txt'),
      $bucket->delete_key('notes.txt'),
      $s3->err,
    ];
    $server->requests;
    return ($server, \@results);
  };

  it 'records the operations of buckets as S3 API calls' => sub {
    $init->(integrations => [Sentry::Integration::LwpUserAgent->new]);
    my $without;
    in_root_span(sub { (undef, $without) = $operations->() });
    $init->();
    my ($server, $results);
    my $root = in_root_span(sub { ($server, $results) = $operations->() });
    $server->requests;

    my $url = sub ($path) { sprintf "http://127.0.0.1:%d$path", $server->port };
    my @expected = (
      [
        'object.get',
        'GetObject',
        'GET',
        '/photos/users/*/avatar.png',
        200,
        'ok',
        'users/*/avatar.png',
      ],
      [
        'object.head',
        'HeadObject',
        'HEAD',
        '/photos/missing',
        404,
        'error',
        'missing',
      ],
      [
        'object.put',
        'PutObject',
        'PUT',
        '/photos/notes.txt',
        200,
        'ok',
        'notes.txt',
      ],
      [
        'object.copy',
        'CopyObject',
        'PUT',
        '/photos/copy.txt',
        200,
        'ok',
        'copy.txt',
      ],
      [
        'object.delete',
        'DeleteObject',
        'DELETE',
        '/photos/notes.txt',
        403,
        'error',
        'notes.txt',
      ],
    );
    is_deeply [$results, spans($root)],
      [
        $without,
        [
          map {
            my ($op, $name, $method, $path, $status, $span_status, $key) = @$_;
            [
              $op,
              "S3 $name",
              {
                $data->($name, $method, $path, $status)->%*,
                'url.full' => $url->($path),
                'aws.s3.key' => $key,
                'sentry.status_code' => "$status",
              },
              $span_status,
              [['http.client', $span_status]],
            ];
          } @expected,
        ],
      ];
  };

  it 'shows keys as they are with send_default_pii' => sub {
    $init->(send_default_pii => 1);
    my $server = Local::HttpServer->start(response('200 OK', 'content'));
    my $root = in_root_span(sub {
      s3($server)->bucket('photos')->get_key('users/12345/avatar.png');
    });
    $server->requests;

    is_deeply [map { $_->{attributes}{'aws.s3.key'} } children($root)],
      ['users/12345/avatar.png'];
  };

  it 'leaves the signature of the request intact' => sub {
    my $server = Local::HttpServer->start(response('200 OK', 'content'));
    in_root_span(sub {
      s3(
        $server,
        authorization_method => 'Net::Amazon::S3::Signature::V4',
      )->bucket('photos')->get_key('a.txt');
    });
    my ($request) = $server->requests->@*;

    my ($signed) = $request =~ /SignedHeaders=([^,\s]+)/;
    is_deeply
      [
        scalar($request =~ /^sentry-trace: /mi),
        scalar($request =~ /^baggage: /mi),
        [grep { /\A(?:host|sentry-trace|baggage)\z/ } split /;/, $signed // ''],
      ],
      [1, 1, ['host']];
  };

  it 'records nothing without a span' => sub {
    my $server = Local::HttpServer->start(response('200 OK', 'content'));
    my $value = s3($server)->bucket('photos')->get_key('a.txt')->{value};
    $server->requests;

    is_deeply [$value, sent_spans()], ['content', []];
  };
};

describe 'Net::Amazon::S3::Client' => sub {
  before each => sub { $init->() };

  it 'records its operations and dies as without the SDK' => sub {
    my $server = Local::HttpServer->start(
      response('200 OK', 'content'),
      error_response('404 Not Found', 'NoSuchKey'),
    );
    my $client = Net::Amazon::S3::Client->new(s3 => s3($server));
    my $object = $client->bucket(name => 'photos')->object(key => 'a.txt');
    my ($value, $error);
    my $root = in_root_span(sub {
      $value = $object->get;
      $error = eval {
        $object->get;
        1;
      }
        ? undef
        : $@;
    });
    $server->requests;

    # The message without the stack trace of confess: a failure shows what
    # the call died with
    is_deeply
      [
        $value,
        ($error // '') =~ /\A(.*?) at /s ? $1 : $error,
        [map { [$_->{name}, $_->{status}] } children($root)],
      ],
      [
        'content',
        'NoSuchKey: Failed',
        [['S3 GetObject', 'ok'], ['S3 GetObject', 'error']],
      ];
  };
};

runtests;
