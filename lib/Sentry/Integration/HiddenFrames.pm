package Sentry::Integration::HiddenFrames;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use List::Util                       qw(any);
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Logger         qw(logger);
use Sentry::Internal::Phases         ();
use Sentry::Scope                    ();
use Sentry::Internal::Stacktrace     ();
use Sentry::Internal::SdkIo          qw(is_sdk_io);
use Sentry::Result                   ();

# caller() layout: the place of the call (package, file, line), the call
# (subroutine to is_require), the pragmas in effect at the place
use constant {
  _CALL_FIRST => Sentry::Internal::Stacktrace::CALLER_SUBROUTINE,
  _CALL_LAST  => Sentry::Internal::Stacktrace::CALLER_IS_REQUIRE,
};

# The frames between _carp_real, reading for visible_frames, and the
# closure of _carp_caller: the reader, the iterator, _carp_visible
use constant _READER_DEPTH => 3;

# The versions of Carp whose internals (_cgc, the entries below) the tests
# run with: those of the perls 5.30 to 5.44 and of CPAN
use constant _CARP_VERSIONS => { map { ($_ => 1) } qw(1.50 1.52 1.54) };

# The entries of Carp's messages: carp, croak, confess, cluck, longmess and
# shortmess all call one of them by name
use constant _CARP_ENTRIES => qw(shortmess_heavy longmess_heavy);

# Raw, the SDK's frames hide from carp and croak where the integration is
# off or the SDK calls Carp itself
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The stack of the Carp message in progress as without the SDK, made when
# Carp first asks for a frame (see _carp_caller). Dynamic: a message may
# start another one (shortmess falls back to longmess, an argument's
# overloaded stringification croaks).
our $Carp_stack;    ## no critic (Variables::ProhibitPackageVars)

# The stack traces the application makes itself show its code as without
# the SDK, whose frames would sit between its calls wherever the SDK wraps
# a request or a method (see Sentry::Internal::Stacktrace->visible_frames). Each
# target on its own: one that changed does not take the others along.
sub install ($self) {

  Sentry::Instrumentation::Patcher::when_loaded(Carp => \&_install_carp);

  # Devel::StackTrace records the stack when it is created, a wrapper of
  # its constructor would be part of it; its frames are made of the
  # recorded ones when first asked for
  _wrap_phased(
    'Devel::StackTrace',
    '_make_frames',
    {
      before => sub ($integration, $context, $trace, @) {
        _fold_recorded($trace);
        return;
      }
    }
  );

  # Its stack traces are set by trace, which records the stack itself, and
  # changed in place (see Sentry::Integration::MojoTemplate)
  _wrap_phased(
    'Mojo::Exception',
    'frames',
    {
      before => sub ($integration, $context, $exception, @args) {
        return
             if @args != 1
          || ref $args[0] ne 'ARRAY'
          || any { ref $_ ne 'ARRAY' } $args[0]->@*;
        return _visible_frames($args[0]);
      },
      arguments => sub ($integration, $context, $visible, $exception, @) {
        return ($exception, $visible);
      },
    }
  );
  $self->activate;
  return;
}

# Carp walks the stack by the caller() _cgc returns (a CORE::GLOBAL::caller
# if there is one), frame by frame, from the innermost each time: the stack
# is folded once per message. These are internals of Carp, so only the
# versions the tests ran with are changed.
sub _install_carp () {
  my $check = _carp_compatibility();
  return logger->log(__PACKAGE__
      . ": Carp's messages keep the SDK's frames, "
      . $check->message)
    if !$check->is_ok;

  # Not phased: the frames Carp reads are counted from the wrapper's
  for my $entry (_CARP_ENTRIES) {
    _around(
      'Carp', $entry,
      sub ($orig, @args) {
        local $Carp_stack = _is_on() ? {} : undef;    ## no critic (Variables::ProhibitLocalVars)
        return $orig->(@args);
      }
    );
  }
  _around(
    'Carp', '_cgc',
    sub ($orig) {
      my ($caller) = $orig->();
      return $Carp_stack ? _carp_caller($Carp_stack, $caller) : $caller;
    }
  );
  return;
}

sub _carp_compatibility () {
  my $version = $Carp::VERSION // 'without version';
  return _CARP_VERSIONS->{$version}
    ? Sentry::Integration::Base::COMPATIBLE
    : Sentry::Result->fail(Sentry::Integration::Base::UNSUPPORTED_VERSION,
      "Carp $version");
}

sub _wrap ($package, $method, $wrapper) {
  Sentry::Instrumentation::Patcher::when_loaded(
    $package => sub { _around($package, $method, $wrapper) });
  return;
}

# Phases: they read recorded frames, not the stack the wrapper is on
sub _wrap_phased ($package, $method, $phases) {
  my $phased = Sentry::Internal::Phases->new(__PACKAGE__,
    __PACKAGE__ . " ${package}::$method", $phases);
  _wrap($package, $method,
    $phased->resolving_wrapper(sub { _integration() // () }));
  return;
}

sub _around ($package, $method, $wrapper) {
  my $check = Sentry::Integration::Base::requires_api([$package, $method]);
  return logger->warn(__PACKAGE__
      . ": the stack traces of $package keep the SDK's frames, "
      . $check->message)
    if !$check->is_ok;
  Sentry::Instrumentation::Patcher::around($package, $method, $wrapper,
    __PACKAGE__);
  return;
}

# Per call, like the wrappers of Sentry::Integration::Base->patch
sub _integration () {
  return undef if is_sdk_io() || ${^GLOBAL_PHASE} eq 'DESTRUCT';
  return Sentry::Scope->get_client->get_integration(__PACKAGE__);
}

sub _is_on () {
  return !!_integration();
}

# Answers caller($height) as asked in Carp's code. Carp's own frames up to
# the entry wrapped above are real; the others are folded once per message
# into $stack, as far as Carp asks (a croak needs few), from the stack of
# $caller (the CORE::GLOBAL::caller in effect, e.g. Sub::Uplevel's) or of
# perl's. Without arguments, as caller(): package, file and line only.
# @DB::args, which Carp prints, are those of the subroutine shown.
sub _carp_caller ($stack, $caller) {
  return sub {
    my $height = $_[0] // 0;

    # One frame below Carp's code. The wrapper calls the entry.
    my ($own, $entry_found) = (0, !!0);
    while (my @frame = $caller ? $caller->($own + 1) : caller($own + 1)) {
      $entry_found = ($frame[0] // '') eq __PACKAGE__ and last;
      $own++;
    }

    my @frame;
    if (!$entry_found || $height < $own) {

      package DB;    ## no critic (Modules::ProhibitMultiplePackages)
      @frame = $caller ? $caller->($height + 1) : caller($height + 1);
    } else {
      $stack->{below} = $own;
      my ($place, $subroutine)
        = _carp_visible($stack, $caller, $height - $own)
        or return;
      {

        package DB;    ## no critic (Modules::ProhibitMultiplePackages)
        @frame
          = $caller
          ? $caller->($own + 1 + $subroutine)
          : caller($own + 1 + $subroutine);
      }
      @frame = _with_place(\@frame, $stack->{real}[$place])->@*;
    }
    return if !@frame;

    my @answer = @_ ? @frame : @frame[0 .. _CALL_FIRST - 1];
    return wantarray ? @answer : $answer[0];
  };
}

# The visible frame $nth from Carp's entry on: the indexes of the frames
# (from the entry on) with its place and its subroutine. Called by the
# closure of _carp_caller only, see _carp_real.
sub _carp_visible ($stack, $caller, $nth) {
  my $visible = $stack->{visible} //= [];
  my $next    = $stack->{next} //= Sentry::Internal::Stacktrace->visible_frames(
    sub ($index) { _carp_real($stack, $caller, $index, _READER_DEPTH) });

  # First the entry, called by its wrapper in Carp's place. Carp called by
  # the SDK itself (its croak, the warnings naming the application's call)
  # names the application's line by the SDK's frames, see
  # Sentry::Internal::Base::hide_from_carp.
  if (!$visible->@*) {
    my @entry = $next->() or return;
    push $visible->@*, \@entry;
    my $index = $entry[0];
    while (my $frame = _carp_real($stack, $caller, ++$index, 1)) {
      next if _is_carp_code($frame->[0] // '');
      $stack->{raw_from} = $entry[0] + 1
        if Sentry::Internal::Stacktrace->is_sdk_call($frame);
      last;
    }
  }

  if (defined $stack->{raw_from} && $nth > 0) {
    my $index = $stack->{raw_from} + $nth - 1;
    return _carp_real($stack, $caller, $index, 1) ? ($index, $index) : ();
  }
  while ($visible->@* <= $nth) {
    my @indexes = $next->() or return;
    push $visible->@*, \@indexes;
  }
  return $visible->[$nth]->@*;
}

# Carp's and the wrappers of its entries: where a message starts another
# one, the outer entry is on the stack
sub _is_carp_code ($package) {
  return $Carp::CarpInternal{$package}    ## no critic (Variables::ProhibitPackageVars)
    || $package eq __PACKAGE__
    || $package eq 'Sentry::Instrumentation::Patcher';
}

# The frame $index from Carp's entry on, read once per message: $depth
# frames are between this and the closure of _carp_caller, which is called
# by Carp's code
sub _carp_real ($stack, $caller, $index, $depth) {
  return $stack->{real}[$index] //= do {
    my $at    = $depth + 2 + $stack->{below} + $index;
    my @frame = $caller ? $caller->($at) : caller($at);
    @frame ? \@frame : undef;
  };
}

# Devel::StackTrace's recorded frames: { caller => [caller() layout], args
# => [...] }, innermost first. Left alone if they look otherwise, and if
# frames were filtered out while recorded (filter_frames_early): runs of
# the SDK's frames would be folded into frames other than their own.
sub _fold_recorded ($trace) {
  my $recorded = $trace->{raw};
  return
       if $trace->{filter_frames_early}
    || ref $recorded ne 'ARRAY'
    || any { ref $_ ne 'HASH' || ref $_->{caller} ne 'ARRAY' } $recorded->@*;

  $trace->{raw} = [map { _recorded_with_place($recorded->@[$_->@*]) }
      _visible([map { $_->{caller} } $recorded->@*])];
  return;
}

sub _recorded_with_place ($called, $place) {
  return { $called->%*,
    caller => _with_place($called->{caller}, $place->{caller}) };
}

# Frames in caller() layout, innermost first
sub _visible_frames ($frames) {
  return [map { _with_place($frames->@[$_->@*]) } _visible($frames)];
}

# The visible ones of frames in caller() layout: [subroutine, place] pairs
# of indexes
sub _visible ($frames) {
  my $next = Sentry::Internal::Stacktrace->visible_frames(sub ($index) {
    $frames->[$index];
  });
  my @visible;
  while (my ($place, $subroutine) = $next->()) {
    push @visible, [$subroutine, $place];
  }
  return @visible;
}

# The call of $called at $place, with the pragmas in effect there (hints,
# warnings, hint hash). The same frame stays as it is.
sub _with_place ($called, $place) {
  return $called if $called == $place;
  return [
    $place->@[0 .. _CALL_FIRST - 1],
    $called->@[_CALL_FIRST .. _CALL_LAST],
    $place->@[_CALL_LAST + 1 .. $place->$#*]
  ];
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::HiddenFrames - Stack traces of the application without
the SDK's frames

=head1 DESCRIPTION

Enabled by default. The SDK wraps requests (L<CGI::Application>'s C<run>,
the Plack middleware, the hooks of the Mojolicious plugin) and the methods
of the modules it instruments. Without this integration, the stack traces
the application makes itself would show the frames of these wrappers
between its own ones, with their own names in place of the wrapped
subroutine's, and the line of a C<confess> could name the SDK.

With it, these stack traces are the same as without the SDK:

=over

=item *

L<Carp>: C<confess>, C<cluck>, C<longmess>, and C<croak> and C<carp>
(including C<$Carp::Verbose>), so also callers of Carp such as
L<Log::Log4perl>'s C<logconfess> and C<logcroak>.

=item *

L<Devel::StackTrace>: C<frames>, C<as_string> and the others, so also the
stack traces of L<Exception::Class>, L<Throwable> and L<Moose> exceptions.

=item *

L<Mojo::Exception>: C<frames>, as set by C<trace> and C<throw>, so also
the exception page of Mojolicious in development.

=back

Each run of frames that would not exist without the SDK is folded into the
application's call that entered it: the frame keeps the application's file
and line and names the subroutine the application called (e.g.
C<CGI::Application::run>), with its arguments. Where the application
called the SDK's API itself (e.g. C<< Sentry::SDK->configure_scope(sub {
... }) >>), the SDK's frames stay: without them, a callback would appear as
called by the application. Stack traces made with C<filter_frames_early>
of L<Devel::StackTrace> keep the SDK's frames, too: frames filtered out
while recorded could make a run fold into the wrong frame.

Perl's C<caller> is not changed: the locations taken from it, the "at FILE
line N" of C<die> and C<warn> and L<Log::Log4perl>'s C<%F>, C<%L> and
C<%M>, name the application's code anyway. When the SDK calls Carp itself
(e.g. for its warnings naming the application's call), Carp sees the SDK's
frames, which it skips (see C<%Carp::Internal> in L<Carp>).

Carp walks the stack frame by frame; the integration folds it once per
message, as far as Carp asks. A C<croak> takes some 0.04 ms longer at a
depth of 30 frames, growing with the depth of the stack.

Sentry's own stack traces leave the SDK's frames out with or without this
integration, and the frame of the framework's glue for the Plack
middleware and the Mojolicious plugin (C<Plack::Component>'s C<to_app>
closure, the closures of Mojolicious' hook chain) as well.

=head2 Versions of Carp

The integration changes internals of L<Carp> (C<_cgc>, C<shortmess_heavy>,
C<longmess_heavy>), so only in the versions the SDK's tests run with: 1.50,
1.52 and 1.54, those of perl 5.30 to 5.44 and of CPAN. With another
version Carp stays as it is, its messages keep the SDK's frames, and the
SDK logs so when debugging (see L<Sentry::SDK/"debug">);
L<Devel::StackTrace> and L<Mojo::Exception> are cleaned anyway.

A new version of Carp is added to C<_CARP_VERSIONS> in this module once
the tests (F<t/integration-hidden-frames.t>) pass with it, e.g. in CI with
the new perl.

The Mojolicious plugin names anonymous actions after their route (see
L<Mojolicious::Plugin::SentrySDK>), also in these stack traces.

To see the SDK's frames, e.g. when debugging the SDK, disable it:

  Sentry::SDK->init({
    disabled_integrations => ['Sentry::Integration::HiddenFrames'],
  });

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
