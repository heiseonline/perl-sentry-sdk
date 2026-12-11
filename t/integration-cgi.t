use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

use Local::Capture qw(capture);
use File::Temp     qw(tempfile);
use IO::Socket::INET;
use Sentry::Internal::JSON qw(decode_json);

# Scripts run as a web server runs CGI scripts: a process of their own,
# the request in its environment

my %Request = (
  GATEWAY_INTERFACE => 'CGI/1.1',
  REQUEST_METHOD    => 'GET',
  REQUEST_URI       => '/cgi-bin/hello.pl/users/12345?page=2',
  SCRIPT_NAME       => '/cgi-bin/hello.pl',
  PATH_INFO         => '/users/12345',
  QUERY_STRING      => 'page=2',
  HTTP_HOST         => 'example.com',
  SERVER_NAME       => 'example.com',
  SERVER_PORT       => 80,
);

# Its END block, compiled before the SDK's, runs after them: the request
# ends there
my $Preamble = <<'PERL';
my $sentry;
END {
  if ($sentry) {
    open my $out, '>', $ENV{TEST_SENT_FILE} or die $!;
    print {$out} Sentry::Internal::JSON::encode_json(
      { events => $sentry->events, root_spans => $sentry->root_spans });
  }
}
use Sentry::Internal::JSON ();
use Sentry::SDK;
use Sentry::Transport::Memory;

sub init_sentry {
  return if $ENV{TEST_WITHOUT_SDK};
  $sentry = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $sentry, traces_sample_rate => 1 });
}
PERL

# %options: env (added to the request's, undef removes), stdin (a handle),
# without_sdk
sub run_cgi ($code, %options) {
  my (undef, $sent_file) = tempfile(UNLINK => 1);
  my %env = (%Request, ($options{env} // {})->%*);
  local %ENV = (%ENV, %env, TEST_SENT_FILE => $sent_file);
  delete @ENV{ grep { !defined $env{$_} } keys %env };
  $ENV{TEST_WITHOUT_SDK} = 1 if $options{without_sdk};

  # The script's file descriptor 0, as a server gives it
  open my $saved_stdin, '<&', \*STDIN or die $!;
  my $stdin_opened
    = $options{stdin}
    ? open(STDIN, '<&', $options{stdin})
    : open(STDIN, '<',  '/dev/null');
  $stdin_opened or die $!;

  my ($stdout, $stderr, $exit_code) = capture {
    system $^X, (map {"-I$_"} grep { !ref } @INC), '-e', "$Preamble\n$code";
    $? >> 8;
  };
  open STDIN, '<&', $saved_stdin or die $!;
  my $sent = do { local (@ARGV, $/) = $sent_file; <> };
  return {
    stdout    => $stdout,
    stderr    => $stderr,
    exit_code => $exit_code,
    (length $sent ? decode_json($sent)->%* : ()),
  };
}

# The root spans of the requests
sub root_spans ($run) {
  return [
    map {
      my $attributes = $_->{attributes};
      +{
        name        => $_->{name},
        source      => $attributes->{'sentry.segment.name.source'}{value},
        origin      => $attributes->{'sentry.origin'}{value},
        status      => $_->{status},
        http_status => $attributes->{'http.response.status_code'}{value},
      }
    } $run->{root_spans}->@*
  ];
}

sub http_statuses ($run) {
  return [map { $_->{http_status} } root_spans($run)->@*];
}

describe 'Sentry::Integration::CGI' => sub {
  it 'names requests of methods it does not know _OTHER' => sub {
    my $run = run_cgi(<<'PERL', env => { REQUEST_METHOD => 'FOO' });
init_sentry();
print "Content-Type: text/plain\r\n\r\nok";
PERL

    is_deeply [map { $_->{name} } root_spans($run)->@*],
      ['_OTHER /cgi-bin/hello.pl/users/*'];
  };

  it 'gives traces_sampler the request' => sub {
    my $run = run_cgi(<<'PERL', env => { HTTP_X_PROBE => 'health' });
Sentry::SDK->init({
  transport      => Sentry::Transport::Memory->new,
  traces_sampler => sub {
    my ($context) = @_;
    print STDERR Sentry::Internal::JSON::encode_json({
      map  { ($_ => $context->{$_}) }
      grep { /\A(?:url|http\.request)\./ } keys %$context
    });
    return 0;
  },
});
print "Content-Type: text/plain\r\n\r\nok";
PERL

    is_deeply decode_json($run->{stderr}),
      {
        'url.full'   => 'http://example.com/cgi-bin/hello.pl/users/12345',
        'url.path'   => '/cgi-bin/hello.pl/users/12345',
        'url.scheme' => 'http',
        'url.query'  => 'page=2',
        'http.request.method'         => 'GET',
        'http.request.header.host'    => ['example.com'],
        'http.request.header.x-probe' => ['health'],
      };
  };

  it 'gives the request a root span, and its events the request' => sub {
    my $run = run_cgi(<<'PERL');
init_sentry();
Sentry::SDK->capture_message('hello');
print "Status: 404 Not Found\r\nContent-Type: text/plain\r\n\r\nno such user";
PERL

    is_deeply [
      root_spans($run),
      [
        map { [
          $_->{transaction}, $_->{request}{url}, $_->{request}{query_string}
        ] } $run->{events}->@*
      ],
      ],
      [
        [{
          name        => 'GET /cgi-bin/hello.pl/users/*',
          source      => 'url',
          origin      => 'auto.http.cgi',
          status      => 'error',
          http_status => 404,
        }],
        [[
          'GET /cgi-bin/hello.pl/users/*',
          'http://example.com/cgi-bin/hello.pl/users/12345',
          { page => 2 }
        ]],
      ];
  };

  # The request runs in the isolation scope of the process: it is the
  # unit of work all the same
  it 'captures a failed request of the request once' => sub {
    my $run = run_cgi(<<'PERL');
init_sentry();
use Sentry::Instrumentation::HttpClient;
my $http = Sentry::Instrumentation::HttpClient->new(origin => 'auto.http.test');
my $fail = sub {
  my ($url) = @_;
  $http->record_response(undef, $http->request(GET => $url), status => 502);
};
$fail->('https://api.example.com/items/1');
$fail->('https://api.example.com/items/2');
print "Status: 502 Bad Gateway\r\n\r\n";
PERL

    is_deeply [map { [$_->{exception}{values}[0]{value}, $_->{request}{url}] }
        $run->{events}->@*],
      [[
        'HTTP Client Error with status code: 502 from https://api.example.com',
        'https://api.example.com/items/1'
      ]];
  };

  it 'reads the request at init, not when it ends' => sub {
    my $run = run_cgi(<<'PERL');
init_sentry();
$ENV{$_} = 'changed' for qw(REQUEST_URI HTTP_HOST REQUEST_METHOD);
Sentry::SDK->capture_message('hello');
print "Content-Type: text/plain\n\nok";
PERL

    is_deeply [
      $run->{events}[0]{request}{url},
      map { $_->{name} } $run->{root_spans}->@*
      ],
      [
        'http://example.com/cgi-bin/hello.pl/users/12345',
        'GET /cgi-bin/hello.pl/users/*'
      ];
  };

  it 'ends with the HTTP status of the CGI header' => sub {
    my @headers = (
      q{print "Content-Type: text/plain\n\nok"},
      q{$| = 1; print "Status: 4"; print "03\r\n"; print "\r\nforbidden"},
      q{print "Location: https://example.org/\n\n"},
      q{print "Location: /elsewhere\n\n"},
      q{print "HTTP/1.1 503 Busy\r\n\r\n"},

      # Buffered by the layer above until the exit
      q{binmode STDOUT, ':encoding(UTF-8)'; print "Status: 201\n\n\x{263a}"},

      # Binary output
      q{binmode STDOUT; print "Status: 404\n\n\xff"},
    );

    is_deeply [
      (map { http_statuses(run_cgi("init_sentry(); $_"))->[0] } @headers),

      # Not read under character layers, which would give it characters
      http_statuses(
        run_cgi(
          q{binmode STDOUT, ':utf8'; init_sentry(); print "Status: 404\n\n"})
      )->[0]
      ],
      [200, 403, 302, undef, 503, 201, 404, undef];
  };

  it 'fails the request of a script that dies' => sub {
    my %runs = map {
      ($_ => run_cgi(<<"PERL"));
init_sentry();
print "Status: 404\\n\\n" if '$_' eq 'after the header';
die "failed\\n";
PERL
    } 'before the header', 'after the header';

    is_deeply {
      map {
        my $run = $runs{$_};
        (
          $_ => [
            root_spans($run)->[0]->@{qw(status http_status)},
            map { thrown_exception($_)->{value} } $run->{events}->@*
          ]
        )
      } keys %runs
    },
      {
        'before the header' => ['error', 500, 'failed'],
        'after the header'  => ['error', 404, 'failed'],
      };
  };

  it 'leaves output, STDERR and exit status as without the SDK' => sub {
    my %scripts = (
      characters => <<'PERL',
binmode STDOUT, ':encoding(UTF-8)';
init_sentry();
$\ = "\n";
print "Content-Type: text/plain; charset=UTF-8\n";
print "caf\x{e9} \x{263a}";
binmode STDOUT;
print STDERR "done";
exit 3;
PERL
      binary => <<'PERL',
init_sentry();
binmode STDOUT, ':utf8';
print "Content-Type: image/jpeg\n\n";
binmode STDOUT;
print "\xff\xd8\xff\xe0";
PERL
      'characters before init' => <<'PERL',
binmode STDOUT, ':encoding(latin1)';
init_sentry();
print "Content-Type: text/plain\n\ncaf\x{e9} \x{263a}";
binmode STDOUT;
print "\xff\xd8";
binmode STDOUT, ':pop';
PERL
      duplicated => <<'PERL',
init_sentry();
open my $copy, '>&', \*STDOUT or die $!;
binmode $copy;
print {$copy} "Content-Type: text/plain\n\nok";
PERL
      wide => <<'PERL',
init_sentry();
print "Content-Type: text/plain\n\n\x{263a}";
close STDOUT;
print "after close";
PERL
      # perl's exit status of an uncaught exception is $!, if set
      'dies at once' => <<'PERL',
init_sentry();
print "Content-Type: text/plain\n\n";
die "failed\n";
PERL
      dies => <<'PERL',
init_sentry();
$| = 1;
print "Content-Type: text/plain\n\npartial";
syswrite STDOUT, " and more";
die "failed\n";
PERL
    );

    my %runs = map {
      my $script = $scripts{$_};
      (
        $_ => [
          map { [$_->@{qw(stdout stderr exit_code)}] } run_cgi($script),
          run_cgi($script, without_sdk => 1)
        ]
      )
    } keys %scripts;

    is_deeply {
      map { ($_ => $runs{$_}[0]) } keys %runs
    }, { map { ($_ => $runs{$_}[1]) } keys %runs };
  };

  it 'leaves the request to the parent of forked children' => sub {
    my $run = run_cgi(<<'PERL');
init_sentry();
print "Content-Type: text/plain\n\nok";
STDOUT->flush;
my $pid = fork // die $!;
if (!$pid) {
  init_sentry();
  print STDERR scalar grep {/via/} PerlIO::get_layers(STDOUT);
  exit 0;
}
waitpid $pid, 0;
PERL

    is_deeply [http_statuses($run), $run->{stderr}], [[200], 1];
  };

  it 'is no request outside of CGI' => sub {
    my $listening = IO::Socket::INET->new(
      LocalAddr => '127.0.0.1',
      LocalPort => 0,
      Listen    => 1
    ) or die "Cannot listen: $!";
    my %runs = (
      script =>
        run_cgi('init_sentry()', env => { GATEWAY_INTERFACE => undef }),
      mod_perl => run_cgi(
        'init_sentry()', env => { GATEWAY_INTERFACE => 'CGI-Perl/1.1' }
      ),
      fastcgi => run_cgi('init_sentry()', stdin => $listening),

      # e.g. HTTP::Server::Simple::CGI
      'server putting requests into %ENV' => run_cgi(
        <<'PERL', env => { GATEWAY_INTERFACE => undef, REQUEST_METHOD => undef }),
@ENV{qw(GATEWAY_INTERFACE REQUEST_METHOD)} = ('CGI/1.1', 'GET');
init_sentry();
PERL
    );

    is_deeply {
      map { ($_ => $runs{$_}{root_spans}) } keys %runs
    },
      {
        script                              => [],
        mod_perl                            => [],
        fastcgi                             => [],
        'server putting requests into %ENV' => []
      };
  };

  it 'is adopted by CGI::Application' => sub {
    my $run = run_cgi(<<'PERL');
package My::App;
use parent 'CGI::Application';
sub setup { $_[0]->run_modes(start => sub { 'hello' }) }
package main;
init_sentry();
My::App->new->run;
PERL

    is_deeply root_spans($run),
      [{
        name        => 'GET My::App#start',
        source      => 'component',
        origin      => 'auto.http.cgi_application',
        status      => 'ok',
        http_status => 200,
      }];
  };

  it 'is adopted by a PSGI application under Plack::Handler::CGI' => sub {
    return pass 'needs Plack' if !eval { require Plack; 1 };

    my $run = run_cgi(<<'PERL');
use Plack::Builder;
use Plack::Handler::CGI;
init_sentry();
Plack::Handler::CGI->new->run(builder {
  enable 'SentrySDK';
  sub { [201, ['Content-Type' => 'text/plain'], ['created']] }
});
PERL

    is_deeply [map { $_->@{qw(name origin http_status)} }
        root_spans($run)->@*],
      ['GET /cgi-bin/hello.pl/users/*', 'auto.http.plack', 201];
  };

  it 'begins when CGI::Application::Plugin::Sentry initializes the SDK' =>
    sub {
      my $run = run_cgi(<<'PERL');
package My::App;
use parent 'CGI::Application';
use CGI::Application::Plugin::Sentry;
sub cgiapp_init {
  $sentry = Sentry::Transport::Memory->new;
  $_[0]->param(
    sentry_options => { transport => $sentry, traces_sample_rate => 1 });
}
sub setup { $_[0]->run_modes(start => sub { 'hello' }) }
package main;
My::App->new->run;
PERL

      is_deeply root_spans($run),
      [{
        name        => 'GET My::App#start',
        source      => 'component',
        origin      => 'auto.http.cgi_application',
        status      => 'ok',
        http_status => 200,
      }];
    };

  it 'stays one request when initialized again' => sub {
    my $run = run_cgi(<<'PERL');
init_sentry();
init_sentry();
print "Status: 404\n\n";
PERL

    is_deeply http_statuses($run), [404];
  };

  it 'is adopted by an FCGI loop run as CGI script' => sub {
    return pass 'needs FCGI' if !eval { require FCGI; 1 };

    my $run = run_cgi(<<'PERL');
use FCGI;
init_sentry();
my $request = FCGI::Request();
while ($request->Accept >= 0) {
  print "Status: 404\n\n";
}
PERL

    is_deeply [map { $_->@{qw(name origin http_status)} }
        root_spans($run)->@*],
      ['GET /cgi-bin/hello.pl/users/*', 'auto.http.cgi', 404];
  };
};

runtests;
