use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Instrumentation::Web::RequestData;
use Sentry::Instrumentation::Web::RequestData::CGI;
use Sentry::Options;
use Sentry::SDK;
use Sentry::Transport::Memory;

describe 'Sentry::Instrumentation::Web::RequestData' => sub {
  describe 'parse_query' => sub {
    it 'decodes UTF-8 and keeps other bytes' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_query(
          'q=%C3%A4+b&q=x&latin=%E4&empty&=nameless',
        ),
        { q => ["\x{e4} b", 'x'], latin => "\xe4", empty => '' },
      );
    };
  };

  # RFC 3875, 4.1.2 and 4.1.3: servers (e.g. nginx with its fastcgi_params)
  # set both empty for a request without body; a header sent empty stays
  describe 'cgi_headers' => sub {
    it 'leaves out an empty CONTENT_TYPE and CONTENT_LENGTH' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->cgi_headers({
          CONTENT_TYPE => '',
          CONTENT_LENGTH => '',
          HTTP_ACCEPT => 'text/html',
          HTTP_X_EMPTY => '',
          HTTP_CONTENT_MD5 => '',
          HTTP_X_UNSET => undef,
        }),
        { Accept => 'text/html', 'X-Empty' => '', 'Content-Md5' => '' },
      );
    };
  };

  describe 'parse_cookies' => sub {
    it 'splits at semicolons' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_cookies(
          ' a=1 ;b=x=y;  a=2; ;flag; e=',
        ),
        { a => [1, 2], b => 'x=y', e => '', '' => 'flag' },
      );
    };

    # Linear time: t/linear-work.t
    it 'keeps inner spaces' => sub {
      is_deeply(
        Sentry::Instrumentation::Web::RequestData->parse_cookies(
          'a' . (' ' x 65536) . 'b=1;c=2',
        ),
        { 'a' . (' ' x 65536) . 'b' => 1, c => 2 },
      );
    };
  };
};

# Mojolicious takes the token for a name
describe 'Sentry::Instrumentation::Web::RequestData::Mojo' => sub {
  it 'keeps a cookie without name under the empty name',
    {
      skip => eval {
        require Mojo::Message::Request;
        1;
      }
        ? undef
        : 'no Mojo',
    },
    sub {
      require Sentry::Instrumentation::Web::RequestData::Mojo;
      my $req = Mojo::Message::Request->new;
      $req->headers->cookie('flag; a=1; e=; opaque');

      is_deeply(
        Sentry::Instrumentation::Web::RequestData::Mojo->new(
          req => $req,
        )->cookies,
        { a => 1, e => '', '' => ['flag', 'opaque'] },
      );
    };
};

describe 'Sentry::Instrumentation::Web::RequestData::CGI' => sub {
  my $body = 'user=jane&password=secret';
  my %request_env = (
    REQUEST_METHOD => 'POST',
    SERVER_NAME => 'example.com',
    SERVER_PORT => 80,
    SCRIPT_NAME => '/app.cgi',
    QUERY_STRING => 'page=2',
    HTTP_HOST => 'example.com',
    HTTP_USER_AGENT => 'test/1.0',
    CONTENT_TYPE => 'application/x-www-form-urlencoded',
    CONTENT_LENGTH => length $body,
  );
  my $described = {
    method => 'POST',
    url => 'http://example.com/app.cgi',
    query_string => { page => 2 },
    headers => {
      Host => 'example.com',
      'User-Agent' => 'test/1.0',
      'Content-Type' => 'application/x-www-form-urlencoded',
      'Content-Length' => length $body,
    },
    data => { user => 'jane', password => '[Filtered]' },
    env => { SERVER_NAME => 'example.com', SERVER_PORT => 80 },
  };

  # Runs $cb in the environment of the request, with its body on STDIN
  my $in_request = sub ($cb) {
    local %ENV = %request_env;
    open my $stdin, '<', \$body or die $!;
    local *STDIN = $stdin;
    require CGI;
    return $cb->(
      Sentry::Instrumentation::Web::RequestData::CGI->new(cgi => CGI->new),
    );
  };

  # As in FastCGI loops that reset %ENV after each request, before the
  # transaction is sent
  it 'describes the request as it was when the data was created' => sub {
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
    on_finish(sub { Sentry::SDK->close });
    my $data = $in_request->(sub ($data) { $data });
    local %ENV = (PATH => '/bin');

    is_deeply $data->full(Sentry::SDK->get_client->get_options), $described;
  };

  it 'leaves out the empty content headers of a request without body' => sub {
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
    on_finish(sub { Sentry::SDK->close });
    local %ENV = (
      %request_env,
      REQUEST_METHOD => 'GET',
      CONTENT_TYPE => '',
      CONTENT_LENGTH => '',
    );
    require CGI;
    my $data = Sentry::Instrumentation::Web::RequestData::CGI->new(
      cgi => CGI->new,
    );

    is_deeply $data->headers, {
      Host => 'example.com',
      'User-Agent' => 'test/1.0',
    };
  };

  # Counts the calls of each method; url dies if asked to
  {
    package Local::CountingCGI;

    sub new($class, %args) {
      bless { calls => {}, %args }, $class;
    }
    sub calls($self) {
      $self->{calls};
    }

    for my $method (qw(
      request_method url url_param http content_type raw_cookie
    )) {
      no strict 'refs';
      *$method = sub ($self, @) {
        $self->{calls}{$method}++;
        die "no url\n" if $method eq 'url' && $self->{url_dies};
        return $method eq 'request_method' ? 'GET' : ();
      };
    }
  }

  it 'asks the CGI object only for the method without client' => sub {
    my $cgi = Local::CountingCGI->new;
    my $data = Sentry::Instrumentation::Web::RequestData::CGI->new(cgi => $cgi);
    my $method = $data->method;

    is_deeply [$method, $cgi->calls], ['GET', { request_method => 1 }];
  };

  it 'reads the request once, failing as it did whenever asked' => sub {
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
    on_finish(sub { Sentry::SDK->close });
    my $cgi = Local::CountingCGI->new(url_dies => 1);
    my $data = Sentry::Instrumentation::Web::RequestData::CGI->new(cgi => $cgi);
    my @errors = map {
      my $method = $_;
      eval {
        $data->$method;
        1;
      }
        ? undef
        : $@;
    } qw(url headers method);

    is_deeply [\@errors, $cgi->calls],
      [["no url\n", "no url\n", "no url\n"], { request_method => 1, url => 1 }];
  };

  # Nothing is sent after the request: it is read when asked
  it 'describes the request during it without client' => sub {
    is_deeply $in_request->(sub ($data) { $data->full(Sentry::Options->new) }),
      $described;
  };
};

runtests;
