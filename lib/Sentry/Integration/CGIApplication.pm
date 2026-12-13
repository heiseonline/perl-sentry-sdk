package Sentry::Integration::CGIApplication;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Scalar::Util                    qw(blessed refaddr weaken);
use Sentry::Integration::DieHandler ();
use Sentry::Internal::Guard         ();
use Sentry::Internal::HttpStatus
  qw(FIRST_REDIRECTION FIRST_SERVER_ERROR FOUND INTERNAL_SERVER_ERROR NOT_FOUND OK);
use Sentry::Internal::Integration::CGIApplication::Dispatch ();
use Sentry::Instrumentation::Patcher                        ();
use Sentry::Internal::Phases                                ();
use Sentry::Internal::Logger                                qw(logger);
use Sentry::Internal::Route                        qw(route_of_pattern);
use Sentry::Internal::Runtime                      qw(PSGI);
use Sentry::Scope                                  ();
use Sentry::Internal::Stacktrace                   ();
use Sentry::Internal::Unhandled                    ();
use Sentry::Internal::Stacktrace::Registry         ();
use Sentry::Internal::TransactionSource            ();
use Sentry::Internal::Try                          qw(try_catch);
use Sentry::Instrumentation                        qw(guarded guarded_callback);
use Sentry::Instrumentation::Web::Request          qw(http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::CGI ();

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The calls of new and run on the stack, see _release_wrappings. Package
# variable for local.
our $Units = 0;    ## no critic (Variables::ProhibitPackageVars)

# The calls of run on the stack. One inside another (of an application a
# run mode runs, or of the same object again) is part of the outer one's
# request: it neither names nor ends it. Package variable for local.
our $Runs = 0;     ## no critic (Variables::ProhibitPackageVars)

# The state of the innermost run. Package variable for local.
our $Running;      ## no critic (Variables::ProhibitPackageVars)

# For Sentry::Internal::Integration::CGIApplication::Dispatch
sub run_depth ($class) { return $Runs }

# Set by CGI::Application::Plugin::Sentry, which initializes the SDK at the
# first request: until then there is no client to have this integration
my $Before_request;

# Of applications that route requests themselves: returns the route of the
# request (e.g. '/articles/:id'), or undef. Called as the request begins:
# before its span starts unless a server integration started it.
has 'route';

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  die "The route of $class is no code reference\n"
    if defined $self->route && ref $self->route ne 'CODE';
  return $self;
}

# Of its root spans and the exceptions it captures
sub origin ($self) {'auto.http.cgi_application'}

# Every CGI::Application subclass of the process is instrumented, whether it
# loads the plugin or not: applications that cannot be changed get the
# spans of their requests from Sentry::SDK->init alone (e.g. in a mod_perl
# startup file).
sub install ($self) {
  Sentry::Instrumentation::Patcher::when_loaded(
    'CGI::Application' => sub {
      return if $self->is_disabled;

      my $check = Sentry::Integration::Base::requires_api([
        'CGI::Application', qw(new run add_callback header_type header_props)
      ]);
      return $self->disable($check) if !$check->is_ok;

      # CGI::Application has no hook around a request, but run() is one.
      # Wrapping it restores the scopes of the process however the request
      # ends.
      # Not phased: the original runs in the request's scopes (in_scopes
      # takes a callback), with a guard capturing exceptions that end the
      # program; and they are active without client, for the plugin
      Sentry::Instrumentation::Patcher::around('CGI::Application', 'run',
        \&_run, __PACKAGE__);
      Sentry::Instrumentation::Patcher::around('CGI::Application', 'new',
        \&_new, __PACKAGE__);
      Sentry::Instrumentation::Patcher::around('CGI::Application',
        'psgi_app', _creating_per_request('CGI::Application::psgi_app'),
        __PACKAGE__)
        if CGI::Application->can('psgi_app');

      # Callbacks of the object run before those of any class, so the
      # request is started before cgiapp_prerun
      state $added
        = CGI::Application->add_callback(init => \&_add_request_callbacks);

      # call_hook dies with "Error executing class callback in prerun
      # stage: $@", with the stack of call_hook for every callback: the
      # callback's own exception is reported instead, as for run modes
      Sentry::Integration::DieHandler->register_rethrowing_sub(
        'CGI::Application::call_hook',
        qr/Error executing (?:object|class) callback in \S+ stage: /);

      # Class callbacks of CGI::Application run last, after cgiapp_prerun
      # and the callbacks of the application's classes, which may choose
      # another run mode; not after those added to CGI::Application later
      state $renaming
        = CGI::Application->add_callback(prerun => \&_after_prerun);
      $self->activate;
    }
  );
  Sentry::Instrumentation::Patcher::when_loaded(
    'CGI::Application::Dispatch::PSGI' => sub {
      return if $self->is_disabled;
      Sentry::Instrumentation::Patcher::around(
        'CGI::Application::Dispatch::PSGI',
        'as_psgi',
        _creating_per_request('CGI::Application::Dispatch::PSGI::as_psgi'),
        __PACKAGE__);
    }
  );
  Sentry::Internal::Integration::CGIApplication::Dispatch->install(__PACKAGE__);
  return;
}

# For CGI::Application::Plugin::Sentry: active without a client, and
# $cb->($app) runs before each request starts
sub instrument_for_plugin ($class, $cb) {
  $Before_request = $cb;
  require Sentry::Internal::Integration;
  Sentry::Internal::Integration->setup([$class->new]);
  return;
}

sub _is_active () {
  return 0 if __PACKAGE__->is_disabled;
  return 1 if $Before_request;
  return !!Sentry::Scope->get_client->get_integration(__PACKAGE__);
}

# Of PSGI applications that create the application object per request
# (psgi_app, CGI::Application::Dispatch::PSGI's as_psgi): served by
# Plack::Middleware::SentrySDK, the request begins before the object, so
# that what cgiapp_init and setup call is part of it, as under a server
# integration. Not without a client: CGI::Application::Plugin::Sentry
# initializes the SDK in prerun, and a request begun before would not be
# traced. Without Plack, as before.
# Whatever the client, as CGI::Application::Plugin::Sentry initializes the
# SDK later: the phases run without integration and context
sub _creating_per_request ($name) {
  my $phases = Sentry::Internal::Phases->new(
    __PACKAGE__,
    __PACKAGE__ . " $name",
    { result => \&_traced_per_request }
  );
  return $phases->wrapper;
}

sub _traced_per_request ($, $, $, $outcome) {
  my $app = $outcome->value;
  return $outcome->result
    if !try_catch(
      sub { require Plack::Middleware::SentrySDK },
      sub ($error) {
        logger->log("Not tracing the creation of applications: $error",
          __PACKAGE__);
        return !!0;
      }
    );
  my $served = Plack::Middleware::SentrySDK->wrap($app);
  return sub ($env) {
    return _is_active()
      && Sentry::Scope->get_client->is_active ? $served->($env) : $app->($env);
  };
}

# Exceptions in cgiapp_init or setup
sub _new ($orig, @args) {
  return $orig->(@args) if !_is_active();
  local $Units = $Units + 1;    ## no critic (Variables::ProhibitLocalVars)
  return Sentry::Internal::Guard->capturing(
    sub { $orig->(@args) },
    sub ($failed, $error) {
      guarded(sub {
        _capture_unhandled($error) if defined $error;

        # In a run mode, the outer run fails if nothing catches it
        _fail_outer_request() if !$Runs;
      }) if $failed;
      _release_wrappings();
    },
    \&_release_wrappings
  );
}

sub _run ($orig, $c, @args) {
  return $orig->($c, @args) if !_is_active();
  local $Units = $Units + 1;    ## no critic (Variables::ProhibitLocalVars)

  # The callbacks find it in the object; one running itself again gets
  # its own and has the outer one's back afterwards
  my $state = { nested => $Runs > 0, outer => $Running };
  local $Running             = $state;       ## no critic (Variables::ProhibitLocalVars)
  local $Runs                = $Runs + 1;    ## no critic (Variables::ProhibitLocalVars)
  local $c->{ +__PACKAGE__ } = $state;       ## no critic (Variables::ProhibitLocalVars)

  my $response = Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    return Sentry::Internal::Guard->capturing(
      sub { $orig->($c, @args) },
      sub ($failed, $error) {
        if ($failed) {
          _end_failed_request($c, $state, $error);
        } else {

          # Left by exit or loop control, in teardown or before it
          _end_request($state);
          _release_request($state);
        }
        _release_wrappings();
      },
      sub (@) {
        _end_request($state);
        _release_wrappings();
      }
    );
  });

  _release_request($state);
  return $response;
}

# The client gets the response printed so far while the events are sent.
# (A tied STDOUT, as of mod_perl, flushes on print with $| set.)
sub _flush_response () {
  guarded(sub { STDOUT->printflush }) if !$ENV{CGI_APP_RETURN_ONLY};
  return;
}

# Once all of teardown has run, not in the integration's callback, which
# runs before most others: what the later callbacks and the application's
# teardown call (e.g. disconnecting from a database) belongs to the request
sub _end_request ($state) {
  my $request = $state->{request} or return;
  guarded(sub { $request->finish($state->{http_status}) });
  return;
}

# A PSGI server writes the response after run returned: with a cleanup
# phase, the events are sent then. The caller of run, or the server
# calling the cleanup, sees $! and $? as without the SDK, not as sending
# leaves them.
sub _release_request ($state) {
  my $request = $state->{request} or return;
  if (my $cleanup = $state->{cleanup}) {
    _flush_response();
    push $cleanup->@*, sub (@) {
      guarded_callback(sub { $request->release });
    };
    return;
  }
  guarded_callback(sub {
    _flush_response();
    $request->release;
  });
  return;
}

# As psgi_app or run_as_psgi run the application, without
# Plack::Middleware::SentrySDK
sub _psgi_env ($c) {
  my $query = $c->query;
  return undef if !blessed $query || !$query->can('env');
  my $env = $query->env;
  return ref $env eq 'HASH' && exists $env->{'psgi.version'} ? $env : undef;
}

sub _add_request_callbacks ($c, @) {
  $c->add_callback(prerun   => \&_prerun);
  $c->add_callback(error    => \&_error);
  $c->add_callback(postrun  => \&_postrun);
  $c->add_callback(teardown => \&_teardown);
  return;
}

sub _prerun ($c, $rm) {
  my $state = $c->{ +__PACKAGE__ } or return;
  $state->{requested_run_mode} = $rm;
  return _prerun_nested($c) if $state->{nested};
  guarded(sub {
    $Before_request->($c) if $Before_request;

    if (my $env = _psgi_env($c)) {
      Sentry::Internal::Runtime->serves_requests(PSGI)
        if !$env->{'psgi.run_once'};
      $state->{cleanup} = $env->{'psgix.cleanup.handlers'}
        if $env->{'psgix.cleanup'};
    }

    my $data
      = Sentry::Instrumentation::Web::RequestData::CGI->new(cgi => $c->query);
    $state->{method} = try_catch(sub { $data->method }, sub ($) {undef});

    my $route = _resolved_route($c)
      // Sentry::Internal::Integration::CGIApplication::Dispatch->route;
    $state->{request} = Sentry::Instrumentation::Web::Request->begin(
      data => $data,
      defined $route
      ? (route => $route)
      : (
        name   => _transaction_name($c, $state, $rm),
        source => Sentry::Internal::TransactionSource::COMPONENT
      ),
      origin => __PACKAGE__->origin,
    );
    _describe_run_mode($c, $rm, $rm);

    Sentry::Scope->get_isolation_scope->add_event_processor(
      _app_hint_processor($c));
  });
}

# The SDK stays as the outer run has it, unless there is none yet: e.g. an
# application with the plugin embedded in one without
sub _prerun_nested ($c) {
  guarded(sub { $Before_request->($c) })
    if $Before_request && !Sentry::Scope->get_client->is_active;
  return;
}

sub _resolved_route ($c) {
  my $integration = Sentry::Scope->get_client->get_integration(__PACKAGE__);
  my $resolver    = $integration && $integration->route or return undef;
  my $route       = try_catch(
    sub { $resolver->($c) },
    sub ($error) {
      logger->error("The route resolver failed: $error");
      return undef;
    }
  );
  return defined $route && length $route ? route_of_pattern($route) : undef;
}

# Prerun may choose another run mode (prerun_mode, e.g. a login page) or
# register the one asked for (CGI::Application::Plugin::AutoRunmode)
sub _after_prerun ($c, @) {
  my $state = $c->{ +__PACKAGE__ } or return;
  guarded(sub { _name_run_modes($c) });
  my $request = $state->{request} or return;
  my $mode    = $c->prerun_mode;
  $mode = $state->{requested_run_mode} if !length $mode;
  guarded(sub {
    $request->set_name(_transaction_name($c, $state, $mode),
      Sentry::Internal::TransactionSource::COMPONENT);
    _describe_run_mode($c, $state->{requested_run_mode}, $mode);
    my $function = _function_name($c, $mode);
    $request->set_function_name($function) if defined $function;
  });
  return;
}

# The key of the run mode, not the method it runs: what the application
# calls it in links and its dispatch table
sub _transaction_name ($c, $state, $rm) {
  return _with_method($state,
    ref($c) . '#' . _run_mode({ $c->run_modes }, $rm));
}

sub _with_method ($state, $name) {
  return http_transaction_name($state->{method}, $name);
}

# A run mode the application lacks runs its AUTOLOAD mode, or fails: the
# run mode parameter is user input, which must not make request names
# (Sentry groups performance data by them) or tag values of its own
use constant _UNKNOWN_RUN_MODE => '<unknown>';

sub _run_mode ($modes, $rm) {
  return $rm if exists $modes->{$rm};
  return exists $modes->{AUTOLOAD} ? 'AUTOLOAD' : _UNKNOWN_RUN_MODE;
}

# The subroutine the run mode runs, as CGI::Application looks it up; an
# anonymous one by the run mode. Undef if nothing serves it.
sub _function_name ($c, $rm) {
  my %modes = $c->run_modes;
  my $mode  = _run_mode(\%modes, $rm);
  return undef if $mode eq _UNKNOWN_RUN_MODE;
  my $target = $modes{$mode};
  my $code   = ref $target eq 'CODE' ? $target : $c->can($target);
  return ref($c) . '::' . (ref $target ? $mode : $target) if !$code;
  return Sentry::Internal::Stacktrace->declared_name($code)
    // ref($c) . "::$mode";
}

# All of them, in order: a subroutine of several run modes is named after
# the same one whichever runs first
sub _name_run_modes ($c) {
  my %modes = $c->run_modes;
  Sentry::Internal::Stacktrace->name_anonymous_sub($modes{$_}, "$_ (run mode)")
    for sort keys %modes;
  return;
}

# When a run mode other than the one asked for runs (AUTOLOAD, a login
# page), events still tell which one was asked for: as tag only if the
# application has it, the raw value in the context
sub _describe_run_mode ($c, $requested, $rm) {
  my %modes       = $c->run_modes;
  my $mode        = _run_mode(\%modes, $rm);
  my $substituted = !exists $modes{$rm} || $rm ne $requested;
  my $isolation   = Sentry::Scope->get_isolation_scope;
  $isolation->set_tags({
    runmode        => $mode,
    'cgiapp.class' => ref $c,
    ($substituted && exists $modes{$requested})
    ? ('runmode.requested' => $requested)
    : (),
  });
  $isolation->set_context(
    cgiapp => $substituted ? { requested_run_mode => $requested } : undef);
  return;
}

# Weak references: the application holds the request, and its destruction
# ends it, also if before_send keeps the hint.
sub _app_hint_processor ($app) {
  weaken($app);
  return sub ($event, $hint) {
    weaken($hint->{cgiapp} = $app) if $app && !$hint->{cgiapp};
    return $event;
  };
}

# Runs before error_mode, which may still turn the error into a response:
# whether it does is known once the response's status is (_teardown).
# Without error_mode, run() dies right afterwards.
sub _error ($c, $error) {
  my $state = $c->{ +__PACKAGE__ } or return;
  $state->{error}  = $error;
  $state->{frames} = Sentry::Internal::Stacktrace::Registry->frames_for($error);
  $state->{variables}
    = Sentry::Internal::Stacktrace::Registry->variables_for($error);
  guarded(sub { _capture_error($state) if !$c->error_mode });
}

# error_mode has answered: what dies from here on is a failure of its own
sub _postrun ($c, @) {
  my $state = $c->{ +__PACKAGE__ } or return;
  $state->{answered} = 1;
  return;
}

# error_mode may have rethrown the exception (`die $error`)
sub _capture_error ($state) {
  return if $state->{captured}++;

  return if _reported_by_inner_run($state);
  Sentry::Internal::Stacktrace::Registry->restore_throw(
    $state->@{qw(error frames variables)})
    if $state->{frames};
  _capture_unhandled($state->{error});
  return;
}

# Of an application the run mode ran
sub _reported_by_inner_run ($state) {
  my $error = $state->{error};
  return grep {
        ref $error
      ? ref $_ && refaddr $_ == refaddr $error
      : !ref $_
      && defined $error
      && $_ eq $error
  } ($state->{reported} // [])->@*;
}

# Exceptions outside of run modes (e.g. in cgiapp_prerun) reach neither the
# error nor the teardown callback. If error_mode died with a run mode's
# exception, the request ends with that one.
# Servers answer an exception with 500, as callers catching it usually do.
# The events are sent before the caller prints its error page: CGI::Application
# has no hook after the response, and in a persistent process nothing else
# would send them before the next request.
sub _end_failed_request ($c, $state, $error) {
  guarded(sub {
    return _end_not_found($state->{request})
      if _lacks_run_mode($c, $state, $error);
    if (exists $state->{error} && !$state->{answered}) {
      _capture_error($state);
    } elsif (defined $error) {
      _capture_unhandled($error);
    }
    # That of a run inside another one fails the outer request only if
    # nothing catches it; the outer run mode then dies of it
    if ($state->{nested}) {
      push $state->{outer}{reported}->@*, $error if $state->{outer};
      return;
    }
    my $request = $state->{request} or return _fail_outer_request();
    $request->fail;

    # Teardown failed: the client has the response already
    if ($state->{printed}) {
      $request->finish($state->{http_status});
      _flush_response();
      return $request->release;
    }
    $request->finish(INTERNAL_SERVER_ERROR)->release_before_response;
  });
  return;
}

# CGI::Application::Dispatch answers a run mode the client asked for and
# nothing serves with 404, as frameworks answer unknown routes: no error.
# Elsewhere the exception leaves run and the server answers 500. Run modes
# the application chose (start_mode, prerun_mode) are its own errors.
sub _lacks_run_mode ($c, $state, $error) {
  my $requested = $state->{requested_run_mode} // return !!0;
  return Sentry::Internal::Integration::CGIApplication::Dispatch->dispatched(
    $Runs)
    && defined $error
    && !ref $error
    && $error =~ /\ANo such run mode /
    && $requested ne $c->start_mode
    && ($c->get_current_runmode // '') eq $requested
    && _run_mode({ $c->run_modes }, $requested) eq _UNKNOWN_RUN_MODE;
}

sub _end_not_found ($request) {
  $request->finish(NOT_FOUND)->release_before_response if $request;
  return;
}

# Before its request began, the application may die in the request of a
# server integration, which must not capture the error again
sub _fail_outer_request () {
  my $request = Sentry::Instrumentation::Web::Request->current or return;
  $request->fail;
  return;
}

# The exceptions of callbacks call_hook's messages wrap (see install) are
# reported by now, or were handled: in a persistent process they may hold
# on to the application, which must not outlive the request. Releasing
# drops all of them: only the outermost new or run does, another one inside
# (e.g. of a second application in a run mode) would drop those of the
# outer one before it reported them.
sub _release_wrappings (@) {
  return if $Units > 1;
  guarded(sub { Sentry::Internal::Stacktrace::Registry->release_wrappings });
  return;
}

sub _capture_unhandled ($error) {
  Sentry::Internal::Unhandled->capture($error, __PACKAGE__->origin);
  return;
}

# An exception error_mode answers with a redirect or a client error (e.g.
# 404 for a "not found" exception) is how the application answers, not a
# failure: only server errors count as failed requests.
# Error pages with status 200 or of unknown status are failures. The
# request ends only after all of teardown (_end_request).
sub _teardown ($c) {
  my $state = $c->{ +__PACKAGE__ } or return;
  guarded(sub {
    my $http_status = $state->{http_status} = _http_status($c);
    $state->{printed} = !$ENV{CGI_APP_RETURN_ONLY} && !_psgi_env($c);
    return if !exists $state->{error} || _is_answer($http_status);
    _capture_error($state);
    $state->{request}->fail if $state->{request};
  });
}

sub _is_answer ($http_status) {
  return
       defined $http_status
    && $http_status >= FIRST_REDIRECTION
    && $http_status < FIRST_SERVER_ERROR;
}

# Nothing if the application prints its headers itself
sub _http_status ($c) {
  my $type = $c->header_type;
  return undef if $type eq 'none';

  my %props    = $c->header_props;
  my ($status) = map { $props{$_} } grep {/\A-?status\z/i} keys %props;
  my ($code)   = ($status // '') =~ /\A\s*(\d{3})/;
  return $code // ($type eq 'redirect' ? FOUND : OK);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::CGIApplication - Requests of every CGI::Application

=head1 SYNOPSIS

  # Once per process, e.g. in a mod_perl startup file: every
  # CGI::Application subclass is instrumented, no code changes needed
  Sentry::SDK->init({ dsn => '...', traces_sample_rate => 0.1 });

=head1 DESCRIPTION

A default integration. As soon as L<CGI::Application> is loaded, every
application of the process, whether it loads
L<CGI::Application::Plugin::Sentry> or not, gets a span per request and
its exceptions captured, as described in
L<CGI::Application::Plugin::Sentry>. Exceptions in C<cgiapp_init> and
C<setup>, i.e. while the application object is created, are captured as
well.

Without the plugin, the SDK must be initialized before the first request,
e.g. at the start of the script or in the startup file of a persistent
server. With it, the plugin initializes the SDK from the application's
C<sentry_options>, and the applications are instrumented even when this
integration is not among the client's integrations.

Run as PSGI application (C<psgi_app>, C<run_as_psgi>) by a server that
serves many requests per process, its requests are those of a server:
events are sent by a sender process, or in the server's cleanup phase (see
L<CGI::Application::Plugin::Sentry/Sending>). The PSGI applications of
C<psgi_app> and of L<CGI::Application::Dispatch::PSGI>'s C<as_psgi>, which
create the application object per request, are served by
L<Plack::Middleware::SentrySDK> if L<Plack> is installed: the request
begins before the object, so that what C<cgiapp_init> and C<setup> call
(e.g. a database) is part of it, as under a server integration, and its
events are sent once the server has written the response. Only those
built after C<< Sentry::SDK->init >> or loading
L<CGI::Application::Plugin::Sentry>, and only for requests while the SDK
is initialized. Requests L<CGI::Application::Dispatch::PSGI> answers itself
(e.g. 404 for a path no rule matches) get a root span as well, named after
the URL. A PSGI application of your own creating the object
(C<< My::App->new(QUERY => CGI::PSGI->new($env))->run_as_psgi >>) needs
the middleware for that:

  builder {
    enable 'SentrySDK';
    sub ($env) { My::App->new(QUERY => CGI::PSGI->new($env))->run_as_psgi };
  };

Inside a request of another integration (e.g. L<Sentry::Integration::ModPerl>
or L<Plack::Middleware::SentrySDK>) the application adopts that request:
its span is renamed after the class and run mode and no second one is
started. An application a run mode runs (or the same object running
again) is part of the request of the one running it: its exceptions are
captured, but it neither names nor ends the request, its events have the
tags and the C<cgiapp> hint of the outer application, and the plugin
initializes the SDK for it only if there is no client yet. Requests
L<CGI::Application::Dispatch> dispatches are named after the rule that
matched (the pattern of a rule of
L<CGI::Application::Dispatch::Regexp> without anchors, and without the
flags of qr// interpolated into it), those of applications routing
requests themselves
after the route a resolver returns (see
L<CGI::Application::Plugin::Sentry/Routes>):

  Sentry::SDK->init({
    integrations => [
      Sentry::Integration::CGIApplication->new(
        route => sub { my ($app) = @_; $app->route_of($app->query->path_info) }),
    ],
  });

In Sentry's stack frames, run modes given as anonymous subroutines are
named after them, e.g. C<My::App::start (run mode)>: Sentry groups stack
frames by function, and in one package the frames of all anonymous
subroutines look alike. One of several run modes is named after the first
of them in alphabetical order. The subroutines themselves keep their
names.

=head1 ARGUMENTS

=head2 route

A code reference returning the route of a request (e.g.
C<'/articles/:id'>, or a regex, named after its pattern like the rules of
L<CGI::Application::Dispatch::Regexp>) or C<undef>, called with the application object as
the request begins: before its root span starts, unless a server
integration (FastCGI, mod_perl, CGI, Plack, also the middleware serving
C<psgi_app>) started it already (see
L<CGI::Application::Plugin::Sentry/Routes>).

=head1 METHODS

=head2 instrument_for_plugin

Internal, for L<CGI::Application::Plugin::Sentry>.

=head2 run_depth

Internal: how many calls of C<run> are on the stack.

=cut
