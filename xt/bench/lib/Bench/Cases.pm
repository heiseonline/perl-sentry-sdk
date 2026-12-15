package Bench::Cases;
use Sentry::Internal::Base;

use Exporter qw(import);
use File::Spec ();

our @EXPORT_OK = qw(cases find_case);

# Each case runs in a process of its own per mode: init installs the
# integrations for the whole process, and what one mode loaded must not
# make another look cheaper. The first mode is the baseline the others are
# compared with. setup returns the operation timed; modules are loaded
# there, not here, as the driver loads this file, too.
#
# Modes:
#   bare   the application without the SDK
#   off    the SDK loaded (plugin, middleware), but without a DSN
#   rate0  initialized, traces_sample_rate 0: errors only
#   rate1  initialized, traces_sample_rate 1: every request traced
#   on     initialized (for cases where sampling does not matter)
#   logs   initialized with enable_logs => ['MojoLog']

use constant DSN => 'https://public@sentry.invalid/1';

my @Cases = (
  {
    name => 'request-psgi',
    title => 'PSGI request (Plack::Middleware::SentrySDK)',
    modes => [qw(bare off rate0 rate1)],
    setup => \&_psgi,
  },
  {
    name => 'request-cgiapp',
    title => 'CGI::Application request (FastCGI-style loop)',
    modes => [qw(bare off rate0 rate1)],
    setup => \&_cgiapp,
  },
  {
    name => 'request-mojo',
    title => 'Mojolicious request (plugin)',
    modes => [qw(bare off rate0 rate1)],
    setup => \&_mojo,
  },
  {
    name => 'capture-exception',
    title => 'die + capture_exception (5 frames deep, rate-limited locals)',
    modes => [qw(off on)],
    setup => \&_capture_exception,
  },
  {
    name => q{capture-exception-deep},
    title => q{die + capture_exception (30 frames, 15 of the application)},
    modes => [qw(off on)],
    setup => \&_capture_exception_deep,
  },
  {
    name => q{die-deep},
    title => q{die caught by the application (30 frames, 15 of it)},
    modes => [qw(off on)],
    setup => \&_die_deep,
  },
  {
    name => 'span',
    title => 'start_span + end (a child of a root span)',
    modes => [qw(off rate0 rate1)],
    setup => \&_span,
  },
  {
    name => 'breadcrumb',
    title => 'add_breadcrumb',
    modes => [qw(off on)],
    setup => \&_breadcrumb,
  },
  {
    name => 'dbi',
    title => 'DBI query (SQLite in memory, prepared, in a root span)',
    modes => [qw(bare rate0 rate1)],
    setup => \&_dbi,
  },
  {
    name => 'http-tiny',
    title => 'outgoing HTTP::Tiny request (socket stubbed, in a root span)',
    modes => [qw(bare rate0 rate1)],
    setup => \&_http_tiny,
  },
  {
    name => 'template-block',
    title => 'Template Toolkit page INCLUDing a BLOCK 20 times (in a root span)',
    modes => [qw(bare off rate0 rate1)],
    setup => sub ($mode) { _template($mode, 'row') },
  },
  {
    name => 'template-file',
    title => 'Template Toolkit page INCLUDing a file 20 times (in a root span)',
    modes => [qw(bare off rate0 rate1)],
    setup => sub ($mode) { _template($mode, 'row.tt') },
  },
  {
    name => 'mojo-log',
    title => 'Mojo::Log line (to /dev/null)',
    modes => [qw(bare on logs)],
    setup => \&_mojo_log,
  },
  {
    name => 'logger',
    title => 'Sentry::SDK->logger->info',
    modes => [qw(off on)],
    setup => \&_logger,
  },
);

sub cases() {
  return @Cases;
}

sub find_case($name) {
  my ($case) = grep { $_->{name} eq $name } @Cases;
  return $case;
}

sub _options($mode, %extra) {
  return {
    dsn => DSN,
    transport => 'Bench::NullTransport',
    traces_sample_rate => $mode eq 'rate1' ? 1 : 0,
    enable_logs => $mode eq 'logs' ? ['MojoLog'] : [],
    %extra,
  };
}

sub _init($mode, %extra) {
  return if $mode eq 'bare' || $mode eq 'off';
  require Bench::NullTransport;
  require Sentry::SDK;
  Sentry::SDK->init(_options($mode, %extra));
  return;
}

# Runs $op inside a root span that is replaced every $per operations, as a
# request does a few of them: the root span's cost is spread over them.
sub _in_root_span($mode, $op, $per = 100) {
  return $op if $mode eq 'bare';
  my ($root, $count) = (undef, 0);
  return sub {
    if (!$root || ++$count % $per == 0) {
      $root->end if $root;
      $root = Sentry::SDK->start_span({ name => 'bench' });
    }
    $op->();
  };
}

sub _psgi_env() {
  open my $input, '<', \q{} or die $!;
  return {
    REQUEST_METHOD => 'GET',
    SCRIPT_NAME => q{},
    PATH_INFO => '/hello',
    REQUEST_URI => '/hello?a=1',
    QUERY_STRING => 'a=1',
    SERVER_NAME => 'localhost',
    SERVER_PORT => 80,
    SERVER_PROTOCOL => 'HTTP/1.1',
    REMOTE_ADDR => '127.0.0.1',
    HTTP_HOST => 'localhost',
    HTTP_USER_AGENT => 'bench',
    'psgi.version' => [1, 1],
    'psgi.url_scheme' => 'http',
    'psgi.input' => $input,
    'psgi.errors' => \*STDERR,
    'psgi.multithread' => q{},
    'psgi.multiprocess' => 1,
    'psgi.run_once' => q{},
    'psgi.streaming' => 1,
    'psgi.nonblocking' => q{},
  };
}

sub _psgi($mode) {
  require Plack::Util;
  my $app = sub ($env) {
    return [200, ['Content-Type' => 'text/plain'], ['hello']];
  };
  if ($mode ne 'bare') {
    require Plack::Middleware::SentrySDK;
    my %options = $mode eq 'off' ? () : _options($mode)->%*;
    $app = Plack::Middleware::SentrySDK->wrap($app, %options);
  }
  return sub {
    my $response = $app->(_psgi_env());
    Plack::Util::foreach($response->[2], sub {});
  };
}

sub _cgiapp($mode) {
  require CGI;
  my $options = $mode eq 'bare' || $mode eq 'off' ? undef : _options($mode);
  require Bench::NullTransport if $options;
  require CGI::Application::Plugin::Sentry if $mode ne 'bare';

  require Bench::CGIApp;

  $ENV{CGI_APP_RETURN_ONLY} = 1;
  $ENV{REQUEST_METHOD} = 'GET';
  $ENV{QUERY_STRING} = 'rm=hello&a=1';
  $ENV{SCRIPT_NAME} = '/app';
  $ENV{PATH_INFO} = '/hello';
  $ENV{REQUEST_URI} = '/app/hello?rm=hello&a=1';
  $ENV{SERVER_NAME} = 'localhost';
  $ENV{SERVER_PORT} = 80;
  $ENV{HTTP_HOST} = 'localhost';
  $ENV{HTTP_USER_AGENT} = 'bench';
  $ENV{REMOTE_ADDR} = '127.0.0.1';

  # What CGI::Fast does per FastCGI request
  return sub {
    CGI::initialize_globals();
    Bench::CGIApp->new(
      QUERY => CGI->new,
      PARAMS => $options ? { sentry_options => $options } : {},
    )->run;
  };
}

sub _mojo($mode) {
  require Mojolicious;
  require Mojo::Transaction::HTTP;
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->routes->get('/hello' => sub ($c) { $c->render(text => 'hello') });
  if ($mode ne 'bare') {
    require Bench::NullTransport;
    $app->plugin(SentrySDK => $mode eq 'off' ? {} : _options($mode));
  }
  return sub {
    my $tx = Mojo::Transaction::HTTP->new;
    $tx->req->method('GET')->url->parse('http://localhost/hello?a=1');
    $tx->req->headers->user_agent('bench');
    $app->handler($tx);

    # What the server does once the response is written: the request ends
    $tx->closed;
    die 'request failed' if $tx->res->code != 200;
  };
}

sub _capture_exception($mode) {
  require Sentry::SDK;
  _init($mode);
  my $deep;
  $deep = sub ($n) { $n ? $deep->($n - 1) : die "failed\n" };
  return sub {
    eval {
      $deep->(5);
      1;
    } or Sentry::SDK->capture_exception($@);
  };
}

# A web application's error: see Bench::DeepStack
sub _capture_exception_deep($mode) {
  my $throw = _deep_stack($mode);
  return sub {
    eval {
      $throw->();
      1;
    } or Sentry::SDK->capture_exception($@);
  };
}

# An exception the application catches: the die handler takes its stack and
# variables all the same, as it cannot know
sub _die_deep($mode) {
  my $throw = _deep_stack($mode);
  return sub {
    eval {
      $throw->();
      1;
    };
  };
}

sub _deep_stack($mode) {
  require Bench::DeepStack;
  require Sentry::SDK;
  _init($mode, in_app_exclude => [Bench::DeepStack->LIBRARY_PACKAGE]);

  # Beyond 200 throws and 50 events a second the SDK takes no variables:
  # a loop of thousands a second would time that instead of their cost
  if ($mode ne 'off') {
    no warnings 'redefine'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    *Sentry::Internal::Stacktrace::LocalVariables::_counts_over = sub { !!0 };
  }
  return sub { Bench::DeepStack::deep_die(15) };
}

sub _breadcrumb($mode) {
  require Sentry::SDK;
  _init($mode);
  return sub {
    Sentry::SDK->add_breadcrumb({
      category => 'bench',
      message => 'a breadcrumb',
      data => { n => 1 },
    });
  };
}

sub _span($mode) {
  require Sentry::SDK;
  _init($mode);
  return _in_root_span($mode, sub {
    Sentry::SDK->start_span({
      name => 'work',
      attributes => { 'sentry.op' => 'function' },
    })->end;
  });
}

sub _dbi($mode) {
  require DBI;
  _init($mode);
  my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', q{}, q{}, {
    RaiseError => 1,
    AutoCommit => 1,
  });
  $dbh->do('CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)');
  $dbh->do(q{INSERT INTO t (name) VALUES ('a'), ('b'), ('c')});
  my $sth = $dbh->prepare('SELECT id, name FROM t WHERE id = ?');
  return _in_root_span($mode, sub {
    $sth->execute(2);
    $sth->fetchall_arrayref;
  });
}

sub _http_tiny($mode) {
  require HTTP::Tiny;

  # Before init, so that the integration wraps the stub as it would the
  # socket code
  {
    no warnings 'redefine';
    *HTTP::Tiny::_request = sub ($http, $method, $url, $args) {
      return {
        url => $url,
        success => 1,
        status => 200,
        reason => 'OK',
        headers => { 'content-type' => 'text/plain' },
        content => 'hello',
        protocol => 'HTTP/1.1',
      };
    };
  }
  _init($mode);
  my $http = HTTP::Tiny->new;
  return _in_root_span($mode, sub {
    $http->get('http://api.example.com/items/1?a=1');
  });
}

# A page rendering a partial per row, as template-heavy applications do:
# the included templates are what the integration instruments most. Files,
# so that Template Toolkit compiles them once, as an application's are.
sub _template($mode, $partial) {
  require File::Temp;
  require Template;
  require Sentry::SDK if $mode ne 'bare';
  _init($mode);
  my $dir = File::Temp::tempdir(CLEANUP => 1);
  _write("$dir/row.tt", "<li>[% item %]</li>\n");
  _write("$dir/page.tt", <<"PAGE");
[% BLOCK row %]<li>[% item %]</li>
[% END %]<ul>
[% FOREACH item IN [1 .. 20] %][% INCLUDE $partial %][% END %]</ul>
PAGE

  my $tt = Template->new(INCLUDE_PATH => $dir) or die Template->error, "\n";
  return _in_root_span($mode, sub {
    my $output = q{};
    $tt->process('page.tt', {}, \$output) or die $tt->error, "\n";
  });
}

sub _write($path, $content) {
  open my $file, '>', $path or die "$path: $!\n";
  print {$file} $content or die "$path: $!\n";
  close $file or die "$path: $!\n";
  return;
}

sub _mojo_log($mode) {
  require Mojo::Log;
  _init($mode);
  open my $null, '>', File::Spec->devnull or die $!;
  my $log = Mojo::Log->new(handle => $null, level => 'info');
  return sub { $log->info('user 42 logged in') };
}

sub _logger($mode) {
  require Sentry::SDK;
  _init($mode);
  my $logger = Sentry::SDK->logger;
  return sub { $logger->info('user %s logged in', [42]) };
}

1;
