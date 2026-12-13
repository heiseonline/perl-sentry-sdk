use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Carp qw(carp croak);
use CGI;
use Devel::StackTrace;
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Integration::HiddenFrames;
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Transport::Memory;

my $Has_plack = eval {
  require Plack::Builder;
  1;
};
my $Has_mojo = eval {
  require Mojolicious;
  require Test::Mojo;
  1;
};
my $Has_log4perl = eval {
  require Log::Log4perl;
  require Log::Log4perl::Appender::TestBuffer;
  1;
};

{
  package My::Error;
  use Exception::Class ('My::Error');
}

{
  # Croaks and carps, as libraries do
  package My::Library;
  use Carp qw(carp croak);

  sub croaking {
    croak 'bad argument';
  }
  sub carping {
    carp 'deprecated';
  }
}

{
  package My::CGIApp;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup($self) {
    $self->start_mode('observe');
    $self->run_modes([qw(observe throw api filtered)]);
  }

  sub observe($self) {
    main::observe();
    return 'ok';
  }

  # A callback the SDK calls
  sub api($self) {
    Sentry::SDK->configure_scope(sub ($) { main::observe() });
    return 'ok';
  }

  # Frames filtered while recorded
  sub filtered($self) {
    $main::Seen = main::comparable(
      Devel::StackTrace->new(
        filter_frames_early => 1,
        ignore_package => 'My::CGIApp',
      )->as_string,
    );
    return 'ok';
  }

  # Exceptions with a stack trace of their own
  sub throw($self) {
    main::throw();
    return 'ok';
  }
}

# Exceptions with a stack trace of their own, and a string, whose stack the
# SDK's die handler records
sub throw() {
  @main::Errors = map { _error_of($_) }
    sub { My::Error->throw('thrown') },
    $Has_mojo ? sub { Mojo::Exception->throw('thrown') } : (),
    sub { die "thrown\n" };
  return;
}

# A copy: $@ itself would change with the next eval
sub _error_of($code) {
  return eval {
    $code->();
    1;
  }
    ? undef
    : $@;
}

# What the application sees of the stack, the same code in each framework:
# its stack traces as text, the messages of croak and carp, and the
# locations Log4perl logs
sub observe() {
  my %seen = (
    confess => Carp::longmess('confessed'),
    stack_trace => Devel::StackTrace->new->as_string,
    exception => do {
      eval { My::Error->throw('thrown') };
      $@->trace->as_string;
    },
    $Has_mojo
      ? (
        mojo_exception => join '',
          map {
            "$_->[3] called at $_->[1] line $_->[2]\n"
          } Mojo::Exception->new('thrown')->trace->frames->@*,
      )
      : (),
    croak => do {
      eval { My::Library::croaking() };
      $@;
    },
    croak_verbose => do {
      local $Carp::Verbose = 1;
      eval { My::Library::croaking() };
      $@;
    },
    carp => do {
      my @warnings;
      local $SIG{__WARN__} = sub ($warning) { push @warnings, $warning };
      My::Library::carping();
      \@warnings;
    },
  );
  if ($Has_log4perl) {
    my $logger = Log::Log4perl->get_logger('observe');
    $logger->info('location');
    eval { $logger->logconfess('logconfessed') };
    $seen{logconfess} = $@;
    my $buffer = Log::Log4perl::Appender::TestBuffer->by_name('observe');
    $seen{log4perl} = $buffer->buffer;
    $buffer->clear;
  }
  $main::Seen = { map { ($_ => comparable($seen{$_})) } keys %seen };
  return;
}

sub _without_addresses($text) {
  return $text =~ s/\(0x[0-9a-f]+\)/(0xADDR)/gr;
}

# The frames from the request helper (see below) on differ per test
sub comparable($seen) {
  return [map { comparable($_) } $seen->@*] if ref $seen eq 'ARRAY';
  return _without_addresses($seen) =~ s/^[^\n]*\bmain::\w+_request\b.*\z//mrs;
}

if ($Has_log4perl) {
  Log::Log4perl->init(\<<~'CONF');
    log4perl.logger.observe = INFO, observe
    log4perl.appender.observe = Log::Log4perl::Appender::TestBuffer
    log4perl.appender.observe.name = observe
    log4perl.appender.observe.layout = PatternLayout
    log4perl.appender.observe.layout.ConversionPattern = %F|%L|%M|%m%n
    CONF
}

# Each request from the same line, so that the outermost frames are alike
sub cgiapp_request($run_mode = 'observe') {
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  local $ENV{REQUEST_METHOD} = 'GET';
  My::CGIApp->new(QUERY => CGI->new({ rm => $run_mode }))->run;
  return $main::Seen;
}

my $psgi_app = sub ($env) {
  observe();
  return [200, [], ['ok']];
};

sub psgi_request($app) {
  $app->({
    REQUEST_METHOD => 'GET',
    PATH_INFO => '/',
    SCRIPT_NAME => '',
    SERVER_NAME => 'localhost',
    SERVER_PORT => 80,
    'psgi.url_scheme' => 'http',
  });
  return $main::Seen;
}

# Named: the plugin names anonymous actions after their route, in their
# frames of all stack traces
sub mojo_action($c) {
  observe();
  $c->render(text => 'ok');
}

sub mojo_app($with_sdk) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK') if $with_sdk;
  $app->routes->get('/' => \&mojo_action);
  return $app;
}

# The connection ids of Mojo::Server::Daemon and the events of EV differ
# per request, the request's headers by those the SDK propagates the trace
# with
sub mojo_request($app) {
  Test::Mojo->new($app)->get_ok('/');
  return {
    map {
      ($_ => _without_request_details($main::Seen->{$_}))
    } keys $main::Seen->%*,
  };
}

sub _without_request_details($seen) {
  return [map { _without_request_details($_) } $seen->@*]
    if ref $seen eq 'ARRAY';
  return (
    $seen =~
    s/(["'])[0-9a-f]{32}\1/"ID"/gr =~
    s/(["'])GET [^"']*\1(?:\.\.\.)?/"REQUEST"/gr =~
    s/(EV::IO=SCALAR\(0xADDR\)'?), \d+/$1, EVENTS/gr
  );
}

# Thrown in a request, as sent: without variables differing per call on
# the stack
sub sent_exceptions($request) {
  $request->();
  return [
    map {
      decode_json(
        _without_addresses(
          encode_json(
            Sentry::Internal::Client::Cores->current->event_from_exception(
              $_,
            )->{exception},
          ),
        ),
      )
    } @main::Errors,
  ];
}

# As without the SDK: before it is initialized, in this process. The API
# calls back only with an active client: one without integrations.
sub with_plain_client($code) {
  my $global = Sentry::Scope->get_global_scope;
  $global->set_client(
    Sentry::Client->new(options => { default_integrations => 0 }),
  );
  my @result = $code->();
  $global->set_client(undef);
  return @result;
}

my %Without_sdk = (
  cgiapp => cgiapp_request(),
  cgiapp_api => with_plain_client(sub { cgiapp_request('api') }),
  $Has_plack ? (plack => psgi_request($psgi_app)) : (),
  $Has_mojo ? (mojolicious => mojo_request(mojo_app(0))) : (),
);

sub init(%options) {
  Sentry::SDK->init({
    dsn => 'http://key@localhost/1',
    transport => Sentry::Transport::Memory->new,
    %options,
  });
  return;
}

describe 'Sentry::Integration::HiddenFrames' => sub {
  before each => sub { init() };

  it 'shows a CGI::Application run mode as without the SDK' => sub {
    is_deeply cgiapp_request(), $Without_sdk{cgiapp};
  };

  it 'shows a Plack application as without the SDK' => {
    skip => $Has_plack ? undef : 'Plack is not installed',
  } => sub {
    my $app = Plack::Builder::builder(sub {
      Plack::Builder::enable('SentrySDK');
      $psgi_app;
    });

    is_deeply psgi_request($app), $Without_sdk{plack};
  };

  it 'shows a Mojolicious route as without the SDK' => {
    skip => $Has_mojo ? undef : 'Mojolicious is not installed',
  } => sub { is_deeply mojo_request(mojo_app(1)), $Without_sdk{mojolicious} };

  # The SDK's frames are left out of Sentry's stack traces anyway: those
  # of exceptions with a Devel::StackTrace are the same with the frames
  # folded
  # Including the framework's glue for the Plack middleware, which the
  # stack traces of the exceptions lack with the integration
  it 'leaves the stack traces sent to Sentry alone' => sub {
    my $plack =
      $Has_plack &&
      Plack::Builder::builder(sub {
        Plack::Builder::enable('SentrySDK');
        sub ($env) {
          throw();
          [200, [], ['ok']];
        };
      });
    my @sent = map {
      init(
        disabled_integrations => $_
          ? ['Sentry::Integration::HiddenFrames']
          : [],
      );
      [
        sent_exceptions(sub { cgiapp_request('throw') }),
        $plack ? sent_exceptions(sub { psgi_request($plack) }) : (),
      ];
    } 0, 1;

    is_deeply $sent[0], $sent[1];
  };

  # Its frames stay: without them, the callback would seem called by the
  # application
  it 'shows a callback given to the SDK\'s API as without wrappers' => sub {
    is_deeply cgiapp_request('api'), $Without_sdk{cgiapp_api};
  };

  # Folded into other frames than their own, they would be wrong
  it 'keeps the SDK\'s frames in stack traces filtered early' => sub {
    my @seen = map {
      init(
        disabled_integrations => $_
          ? ['Sentry::Integration::HiddenFrames']
          : [],
      );
      cgiapp_request('filtered');
    } 0, 1;

    is_deeply $seen[0], $seen[1];
  };

  # To debug the SDK
  it 'shows the SDK\'s frames when disabled' => sub {
    init(disabled_integrations => ['Sentry::Integration::HiddenFrames']);

    like cgiapp_request()->{confess}, qr/^\tSentry::Internal::Guard::call\(/m;
  };
};

runtests;
