use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime qw(linear_ok);
use Sentry::Instrumentation::Web::RequestData;
use Sentry::Instrumentation::Web::RequestData::CGI;

describe 'Sentry::Instrumentation::Web::RequestData' => sub {
  describe 'parse_query' => sub {
    it 'decodes UTF-8 and keeps other bytes' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_query(
          'q=%C3%A4+b&q=x&latin=%E4&empty&=nameless'),
        { q => ["\x{e4} b", 'x'], latin => "\xe4", empty => '' }
      );
    };
  };

  describe 'parse_cookies' => sub {
    it 'splits at semicolons' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_cookies(
          ' a=1 ;b=x=y;  a=2; ;flag; e='),
        { a => [1, 2], b => 'x=y', e => '', '' => 'flag' }
      );
    };

    it 'takes linear time on inner spaces' => sub {
      my $header_of = sub ($size) { 'a' . (' ' x $size) . 'b=1;c=2' };
      linear_ok(
        sub ($size) {
          my $header = $header_of->($size);
          sub {
            Sentry::Instrumentation::Web::RequestData->parse_cookies($header);
          }
        },
        4096
      );
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_cookies(
          $header_of->(65536)
        ),
        { 'a' . (' ' x 65536) . 'b' => 1, c => 2 }
      );
    };
  };
};

# Mojolicious takes the token for a name
describe 'Sentry::Instrumentation::Web::RequestData::Mojo' => sub {
  it 'keeps a cookie without name under the empty name',
    { skip => eval { require Mojo::Message::Request; 1 } ? undef : 'no Mojo' },
    sub {
      require Sentry::Instrumentation::Web::RequestData::Mojo;
      my $req = Mojo::Message::Request->new;
      $req->headers->cookie('flag; a=1; e=; opaque');

      is_deeply(
        Sentry::Instrumentation::Web::RequestData::Mojo->new(req => $req)
        ->cookies,
        { a => 1, e => '', '' => ['flag', 'opaque'] }
      );
    };
};

describe 'Sentry::Instrumentation::Web::RequestData::CGI' => sub {
  # As in FastCGI loops that reset %ENV after each request, before the
  # transaction is sent
  it 'describes the request as it was when the data was created' => sub {
    my $body = 'user=jane&password=secret';
    my $data = do {
      local %ENV = (
        REQUEST_METHOD  => 'POST',
        SERVER_NAME     => 'example.com',
        SERVER_PORT     => 80,
        SCRIPT_NAME     => '/app.cgi',
        QUERY_STRING    => 'page=2',
        HTTP_HOST       => 'example.com',
        HTTP_USER_AGENT => 'test/1.0',
        CONTENT_TYPE    => 'application/x-www-form-urlencoded',
        CONTENT_LENGTH  => length $body,
      );
      open my $stdin, '<', \$body or die $!;
      local *STDIN = $stdin;
      require CGI;
      Sentry::Instrumentation::Web::RequestData::CGI->new(cgi => CGI->new);
    };
    local %ENV = (PATH => '/bin');

    is_deeply $data->full,
      {
        method       => 'POST',
        url          => 'http://example.com/app.cgi',
        query_string => { page => 2 },
        headers      => {
          Host             => 'example.com',
          'User-Agent'     => 'test/1.0',
          'Content-Type'   => 'application/x-www-form-urlencoded',
          'Content-Length' => length $body,
        },
        data => { user        => 'jane',        password    => '[Filtered]' },
        env  => { SERVER_NAME => 'example.com', SERVER_PORT => 80 },
      };
  };
};

runtests;
