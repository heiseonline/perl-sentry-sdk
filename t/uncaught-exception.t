use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(capture);
use IO::Socket::INET ();
use Local::HttpServer;
use Mock::Sentry::Delivery;
use POSIX ();
use Sentry::Internal::JSON qw(decode_json json_false);
use Test::More;

# An exception no eval catches ends the program, e.g. of a CGI or cron
# script: it is captured once, the program ends as without the SDK.
# Each program runs in a process of its own, see Local::EventsAtExit.
sub run_program($code, %options) {
  local @ENV{keys(($options{env} // {})->%*)} = values(
    ($options{env} // {})->%*
  );
  my $module = $options{manual}
    ? '-MLocal::EventsAtExit=manual'
    : '-MLocal::EventsAtExit';
  my ($stdout, $stderr, $exit_code) = capture {
    system $^X, (map { "-I$_" } grep { !ref } @INC), $module, '-e', $code;
    $? >> 8;
  };
  return {
    exit_code => $exit_code,
    stderr => $stderr,
    # Lines of the program's own output (e.g. CGI::Carp's error page) are
    # no events
    events => [map { decode_json($_) } grep { /\A\{/ } split /\n/, $stdout],
  };
}

# How the program ends without the SDK: perl's exit status for an
# uncaught exception depends on $!, i.e. on the platform
sub without_sdk($code) {
  my ($stdout, $stderr, $exit_code) = capture {
    system $^X, '-e', $code;
    $? >> 8;
  };
  return { exit_code => $exit_code, stderr => $stderr };
}

# The events a program sends to a Sentry server before it exits; the SDK
# is initialized from the environment (Sentry::SDK::Auto)
sub sent_at_exit($code) {
  my $server = Local::HttpServer->start(Local::HttpServer->ok);
  local $ENV{SENTRY_DSN} = 'http://key@127.0.0.1:' . $server->port . '/1';
  capture {
    system $^X,
      (map { "-I$_" } grep { !ref } @INC),
      '-MSentry::SDK::Auto',
      '-e',
      $code;
  };
  return [
    map {
      my ($body) = /\r\n\r\n(.*)\z/s;
      grep { $_->{exception} }
        map { $_->{payload} }
        Mock::Sentry::Delivery::parse_envelope($body)->{items}->@*;
    } $server->requests->@*,
  ];
}

sub uncaught($type, $value, $frame) {
  return {
    level => 'error',
    exceptions => [
      {
        type => $type,
        value => $value,
        mechanism => {
          type => 'auto.perl.uncaught_exception',
          handled => json_false,
        },
        frame => $frame,
      },
    ],
  };
}

sub run_without_events($code) {
  my $result = run_program($code);
  return [$result->{exit_code}, $result->{events}];
}

subtest 'captured' => sub {
  is_deeply run_program(<<'PERL'),
sub fails { die "failed\n" }
fails();
PERL
    {
      exit_code => 255,
      stderr => "failed\n",
      events => [uncaught('Error', 'failed', 'main::fails:1')],
    },
    'string thrown in a subroutine';

  my $object = run_program(q{die bless {}, 'My::Error'});
  is_deeply
    [
      $object->{exit_code},
      map { $_->{exceptions}[0]{type} } $object->{events}->@*,
    ],
    [255, 'My::Error'],
    'object';

  # The exit status is $! or $? if set, as without the SDK, which must not
  # change them when it captures
  is_deeply run_program(q{$! = 5; die "with errno\n"}),
    {
      exit_code => 5,
      stderr => "with errno\n",
      events => [uncaught('Error', 'with errno', ':1')],
    },
    'exit status from $!';

  # The compilation fails: the first error is the cause, the messages
  # perl adds while it gives up are no events of their own
  is_deeply run_program(q{BEGIN { die "in BEGIN\n" }}),
    {
      exit_code => 255,
      stderr => "in BEGIN\nBEGIN failed--compilation aborted at -e line 1.\n",
      events => [uncaught('Error', 'in BEGIN', 'main::BEGIN:1')],
    },
    'die in a BEGIN block';

  my $with_status = q{system $^X, '-e', 'exit 3'; die "failed\n"};
  is_deeply run_program($with_status),
    {
      without_sdk($with_status)->%*,
      events => [uncaught('Error', 'failed', ':1')],
    },
    'exit status from $?';

  my $in_end = q{END { die "in END\n" }};
  is_deeply run_program($in_end),
    {
      without_sdk($in_end)->%*,
      events => [
        uncaught('Error', "in END\nEND failed--call queue aborted.", ':0'),
      ],
    },
    'die in an END block';

  # A handler of the application installed before init still runs
  is_deeply run_program(<<'PERL', manual => 1),
BEGIN { $SIG{__DIE__} = sub { print STDERR "handler: @_" } }
BEGIN { Local::EventsAtExit->init }
die "with handler\n";
PERL
    {
      exit_code => 255,
      stderr => "handler: with handler\nwith handler\n",
      events => [uncaught('Error', 'with handler', ':3')],
    },
    'with a die handler of the application';
};

# CGI::Carp stamps each line of the message with the time for the server's
# error log, which the value of the event must not contain: the issue's
# title would differ on every event
# Under fatalsToBrowser, Perl 5.42 makes CGI::Carp stamp the message twice;
# the SDK in front of it leaves one stamp, which is no difference worth a test
subtest 'CGI::Carp' => sub {
  my $stamps = qr/(?:\[\w{3} [^\]]+\] (?:\S+: (?=\[))?)+/;
  my $without_time = sub ($result) {
    return {
      $result->%*,
      stderr => $result->{stderr} =~ s/^$stamps/[time] /gmr,
    };
  };
  my %programs = (
    die => [
      q{use CGI::Carp; sub fails { die "request failed\n" } fails()},
      uncaught('Error', 'request failed', 'main::fails:1'),
    ],
    lines => [
      q{use CGI::Carp; die "first\nsecond\n"},
      uncaught('Error', "first\nsecond", ':1'),
    ],
    croak => [
      q{use CGI::Carp; sub fails { CGI::Carp::croak('croaked') } fails()},
      uncaught('Error', 'croaked', 'main::fails:1'),
    ],
    set_progname => [
      q{use CGI::Carp; BEGIN { CGI::Carp::set_progname('my.cgi') }} .
        q{ die "named\n"},
      uncaught('Error', 'named', ':1'),
    ],
    fatalsToBrowser => [<<'PERL', uncaught('Error', 'to browser', ':4')],
use CGI::Carp qw(fatalsToBrowser);
# As Sentry::SDK::Auto does; without the SDK, there is nothing to call
BEGIN { Sentry::Integration::DieHandler->to_front if $INC{'Sentry/SDK.pm'} }
die "to browser\n";
PERL
  );

  for my $name (sort keys %programs) {
    my ($code, $event) = $programs{$name}->@*;
    is_deeply $without_time->(run_program($code)),
      { $without_time->(without_sdk($code))->%*, events => [$event] },
      $name;
  }

  is_deeply
    run_program(
      q{use CGI::Carp; die "[Mon Jan  1 00:00:00 2024] x: y\n"},
    )->{events},
    [uncaught('Error', '[Mon Jan  1 00:00:00 2024] x: y', ':1')],
    'a stamp of another script stays';
};

subtest 'not captured' => sub {
  is_deeply run_without_events(q{eval { die "caught\n" }; exit 3}),
    [3, []],
    'caught exception';
  is_deeply run_without_events(q{eval 'die "caught\n"'; exit 0}),
    [0, []],
    'caught in a string eval';
  is_deeply
    run_without_events(q{BEGIN { eval { require Does::Not::Exist } } exit 0}),
    [0, []],
    'failing require in an eval at compile time';
  is_deeply
    run_without_events(q{eval q{BEGIN { die "compile time\n" }}; exit 0}),
    [0, []],
    'die in BEGIN inside a string eval';
  # As persistent processes load optional modules
  is_deeply run_without_events(q{eval { require Lazy::UsesMissing }; exit 0}),
    [0, []],
    'module failing to compile, required in an eval';
  is_deeply run_without_events(<<'PERL'), [0, []], 'die in DESTROY';
sub My::Object::DESTROY { die "in DESTROY\n" }
{ my $object = bless {}, 'My::Object' }
exit 0;
PERL

  # The application hides the SDK's handler
  is_deeply run_without_events(q{local $SIG{__DIE__}; die "hidden\n"}),
    [255, []],
    'die handler of the application in effect';

  is_deeply run_without_events(<<'PERL'), [255, []], 'disabled';
use Sentry::Integration::DieHandler;
Local::EventsAtExit->init({
  integrations => [Sentry::Integration::DieHandler->new(capture_uncaught => 0)]
});
die "not reported\n";
PERL
};

# Rethrown after it was captured, an exception is no new event
subtest 'captured before' => sub {
  for my $exception (q{"rethrown\n"}, q{bless {}, 'My::Error'}) {
    my $result = run_program(<<"PERL");
eval { die $exception } or do {
  Sentry::SDK->capture_exception(\$@);
  die \$@;
};
PERL
    is_deeply
      [
        $result->{exit_code},
        map { $_->{exceptions}[0]{mechanism}{type} } $result->{events}->@*,
      ],
      [255, 'generic'],
      "$exception, captured by the application";
  }

  for my $exception (q{"thrown\n"}, q{bless {}, 'My::Error'}) {
    my $result = run_program(<<"PERL");
my \$exception = $exception;
Sentry::SDK->capture_exception(\$exception);
die \$exception;
PERL
    is_deeply
      [
        $result->{exit_code},
        map { $_->{exceptions}[0]{mechanism}{type} } $result->{events}->@*,
      ],
      [255, 'generic'],
      "$exception, captured before it is thrown";
  }

  # E.g. by a job the program runs in scopes of its own
  my $in_scope = run_program(<<'PERL');
Sentry::SDK->with_isolation_scope(sub {
  eval { die "in a job\n" } or do { Sentry::SDK->capture_exception($@); die $@ };
});
PERL
  is_deeply
    [map { $_->{exceptions}[0]{mechanism}{type} } $in_scope->{events}->@*],
    ['generic'],
    'captured in other scopes';

  # The same message thrown again elsewhere is another error
  my $result = run_program(<<'PERL');
sub fails { die "again\n" }
eval { fails() } or Sentry::SDK->capture_exception($@);
sub other { die "again\n" }
other();
PERL
  is_deeply
    [map { $_->{exceptions}[0]{mechanism}{type} } $result->{events}->@*],
    ['generic', 'auto.perl.uncaught_exception'],
    'the same message thrown again';
};

subtest 'web integrations' => sub {
  # E.g. in a FastCGI loop, whose integration finishes the request at exit
  my $in_request = run_program(<<'PERL');
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
our $request;
END { print STDERR 'failed: ', $request->failed, "\n" }
Sentry::Instrumentation::Web::Request->in_scopes(sub {
  $request = Sentry::Instrumentation::Web::Request->begin(
    data => Sentry::Instrumentation::Web::RequestData::Env->new(environment => {}));
  die "in a request\n";
});
PERL
  is_deeply
    [
      $in_request->{stderr},
      map { $_->{exceptions}[0]{mechanism}{type} } $in_request->{events}->@*,
    ],
    ["in a request\nfailed: 1\n", 'auto.perl.uncaught_exception'],
    'fails the request it happens in';

  # E.g. logged by the application, which reports it
  my $reported = run_program(<<'PERL');
use Sentry::SDK;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;
our $request;
END { print STDERR 'failed: ', $request->failed, "\n" }
Sentry::Instrumentation::Web::Request->in_scopes(sub {
  $request = Sentry::Instrumentation::Web::Request->begin(
    data => Sentry::Instrumentation::Web::RequestData::Env->new(environment => {}));
  eval { die "reported\n" };
  Sentry::SDK->capture_exception($@);
  die $@;
});
PERL
  is_deeply
    [
      $reported->{stderr},
      map { $_->{exceptions}[0]{mechanism}{type} } $reported->{events}->@*,
    ],
    ["reported\nfailed: 1\n", 'generic'],
    'fails the request of an exception reported before';

  my $cgi_application = <<'PERL';
package My::App;
use parent 'CGI::Application';
sub setup {
  my ($self) = @_;
  die "setup failed\n" if $ENV{FAIL_SETUP};
  $self->start_mode('dies');
  $self->run_modes(['dies']);
}
sub dies { die "run mode died\n" }
package main;
PERL
  my %cgi = (
    GATEWAY_INTERFACE => 'CGI/1.1',
    REQUEST_METHOD => 'GET',
    QUERY_STRING => '',
    SERVER_NAME => 'example.com',
    SERVER_PORT => 80,
    CGI_APP_RETURN_ONLY => 1,
  );

  my $run_mode = run_program(
    "$cgi_application My::App->new->run;",
    env => \%cgi,
  );
  is_deeply
    [
      $run_mode->{exit_code},
      map {
        [$_->{exceptions}[0]->@{qw(value mechanism)}]
      } $run_mode->{events}->@*,
    ],
    [
      255,
      [
        'run mode died',
        { type => 'auto.http.cgi_application', handled => json_false },
      ],
    ],
    'CGI::Application run mode under CGI';

  # As CGI scripts wrap the application
  my $wrapped = run_program(
    "$cgi_application eval { My::App->new->run; 1 } or die \$@;",
    env => \%cgi,
  );
  is_deeply
    [
      $wrapped->{exit_code},
      map { $_->{exceptions}[0]{mechanism}{type} } $wrapped->{events}->@*,
    ],
    [255, 'auto.http.cgi_application'],
    'CGI::Application error rethrown by the script';

  my $setup = run_program("$cgi_application My::App->new->run;", env => {
    %cgi,
    FAIL_SETUP => 1,
  });
  is_deeply
    [
      $setup->{exit_code},
      map { $_->{exceptions}[0]{mechanism}{type} } $setup->{events}->@*,
    ],
    [255, 'auto.http.cgi_application'],
    'CGI::Application setup under CGI';

  SKIP: {
    skip 'Plack is not installed', 2 if !eval {
      require Plack;
      1;
    };

    my $plack = run_program(<<'PERL', env => \%cgi);
use Plack::Builder;
use Plack::Handler::CGI;
Plack::Handler::CGI->new->run(
  builder { enable 'SentrySDK'; sub { die "app died\n" } });
PERL
    is_deeply
      [
        $plack->{exit_code},
        map { $_->{exceptions}[0]{mechanism}{type} } $plack->{events}->@*,
      ],
      [255, 'auto.http.plack'],
      'Plack application under CGI';

    # The middleware's request failed by CGI::Application already, which
    # died with an error of its own
    my $nested = run_program(<<"PERL", env => \%cgi);
$cgi_application
use Plack::Builder;
use Plack::Handler::CGI;
Plack::Handler::CGI->new->run(
  builder { enable 'SentrySDK'; sub { My::App->new->run } });
PERL
    is_deeply
      [
        $nested->{exit_code},
        map { $_->{exceptions}[0]{mechanism}{type} } $nested->{events}->@*,
      ],
      [255, 'auto.http.cgi_application'],
      'CGI::Application in a Plack application under CGI';
  }
};

SKIP: {
  skip 'Mojolicious is not installed', 1 if !eval {
    require Mojolicious;
    1;
  };

  subtest 'Mojolicious' => sub {
    my $timer = run_program(
      <<'PERL',
use Mojo::IOLoop;
# Without its default subscriber, which only warns, errors are fatal
Mojo::IOLoop->singleton->reactor->unsubscribe('error');
Mojo::IOLoop->timer(0 => sub { die "timer died\n" });
Mojo::IOLoop->start;
PERL
      # EV only warns about exceptions of its callbacks
      env => { MOJO_REACTOR => 'Mojo::Reactor::Poll' },
    );
    is_deeply
      [
        $timer->{exit_code},
        map {
          [$_->{exceptions}[0]->@{qw(value mechanism)}]
        } $timer->{events}->@*,
      ],
      [
        255,
        [
          'timer died',
          { type => 'auto.function.mojo_reactor', handled => json_false },
        ],
      ],
      'exception of a timer, which the loop rethrows';

    my $not_captured = run_program(<<'PERL', env => {
use Mojo::IOLoop;
use Sentry::Integration::MojoIOLoop;
Local::EventsAtExit->init({
  integrations => [Sentry::Integration::MojoIOLoop->new(capture_errors => 0)]
});
Mojo::IOLoop->singleton->reactor->unsubscribe('error');
Mojo::IOLoop->timer(0 => sub { die "timer died\n" });
Mojo::IOLoop->start;
PERL
      MOJO_REACTOR => 'Mojo::Reactor::Poll',
    });
    is_deeply
      [
        map {
          [$_->{exceptions}[0]->@{qw(value mechanism)}]
        } $not_captured->{events}->@*,
      ],
      [
        [
          'Mojo::Reactor::Poll: Timer failed: timer died',
          { type => 'auto.perl.uncaught_exception', handled => json_false },
        ],
      ],
      'exception of a timer, not captured by the Mojo::IOLoop integration';

    # Sent by the flush at exit, by the HTTP transport the plugin keeps
    my $taken = IO::Socket::INET->new(
      LocalAddr => '127.0.0.1',
      LocalPort => 0,
      Listen => 1,
    ) or die "Cannot listen: $!";
    my $listen = 'http://127.0.0.1:' . $taken->sockport;
    my $free = 'http://127.0.0.1:0';

    my %startup = (
      'at the top level of a lite app' => <<'PERL',
use Mojolicious::Lite;
plugin 'SentrySDK';
die "startup failed\n";
PERL
      'in startup() of an application class' => <<'PERL',
package My::App;
use Mojo::Base 'Mojolicious';
sub startup { $_[0]->plugin('SentrySDK'); die "startup failed\n" }
package main;
require Mojolicious::Commands;
Mojolicious::Commands->start_app('My::App', 'eval', '1');
PERL
      map {
        (
          "in before_server_start of $_" => <<"PERL",
use Mojolicious::Lite;
plugin 'SentrySDK';
app->hook(before_server_start => sub { die "startup failed\\n" });
app->start('$_', '-l', '$free');
PERL
          "$_ failing to listen" => <<"PERL",
use Mojolicious::Lite;
plugin 'SentrySDK';
app->start('$_', '-l', '$listen');
PERL
        )
      } qw(daemon prefork),
    );
    for my $case (sort keys %startup) {
      is_deeply
        [
          map {
            my $exception = thrown_exception($_);
            [
              $exception->{mechanism}{type},
              !!($exception->{value} =~
                /\A(?:startup failed|Can't create listen socket)/),
            ];
          } sent_at_exit($startup{$case})->@*,
        ],
        [['auto.perl.uncaught_exception', !!1]],
        "die $case";
    }

    my $command = run_program(<<'PERL');
use Mojolicious::Lite;
plugin 'SentrySDK';
app->start('eval', 'die "in a command\n"');
PERL
    is_deeply
      [
        $command->{exit_code},
        map {
          [$_->{exceptions}[0]->@{qw(value mechanism)}]
        } $command->{events}->@*,
      ],
      [
        255,
        [
          'in a command',
          { type => 'auto.perl.uncaught_exception', handled => json_false },
        ],
      ],
      'command';
  };
}

done_testing;
