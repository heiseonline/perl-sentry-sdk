package Sentry::Stacktrace;
use Sentry::Base -base;

use Hash::Util                 qw(lock_hashref_recurse);
use Sentry::Stacktrace::Frame  ();
use Sentry::Stacktrace::Origin ();

# Indexes in caller() layout: [package, filename, line, subroutine, hasargs,
# wantarray, evaltext]. Also used by other modules handling caller frames.
use constant { CALLER_SUBROUTINE => 3, CALLER_EVALTEXT => 6, };

# The SDK's own frames (and those of helpers wrapping every call) are noise
use constant _NOISE_MODULES => lock_hashref_recurse({
  map { ($_ => 1) }
    qw(Mojolicious::Plugin::SentrySDK
    CGI::Application::Plugin::Sentry Plack::Middleware::SentrySDK
    Plack::Middleware::SentrySDK::Body Class::MOP CGI::Carp Try::Tiny)
});

# Frames in caller() layout, innermost first, like Mojo::Exception->frames
has caller_frames          => sub { [] };
has origin                 => sub { Sentry::Stacktrace::Origin->new };
has include_source_context => 1;

has frame_filter => sub {
  sub ($frame) {
    my $module = $frame->module // '';
    return !(exists _NOISE_MODULES->{$module} || $module =~ /\ASentry::/);
  }
};

# Sentry's order: outermost first
has frames => sub ($self) { [$self->_build_frames] };

# The current stack as seen by the calling subroutine: the innermost frame is
# the place where it was called
sub from_caller ($package, @attributes) {
  my @frames;
  my $level = 1;
  while (my @caller = caller($level++)) {
    push @frames, [@caller[0 .. CALLER_EVALTEXT]];
  }

  return $package->new(caller_frames => \@frames, @attributes);
}

# caller() reports the subroutine that was called at a location, Sentry wants
# the one containing it: that is the subroutine of the next outer frame.
# Eval blocks are skipped, their code belongs to the enclosing subroutine:
# their frame (without evaltext) only repeats the place of the eval, which
# the next inner frame names again. Eval strings and require have code of
# their own. An empty name hides the function (see
# Sentry::Integration::MojoTemplate).
sub _build_frames ($self) {
  my $origin = $self->origin;

  my (@frames, $enclosing);
  for my $caller_frame (reverse $self->caller_frames->@*) {
    my ($module, $filename, $line, $subroutine) = $caller_frame->@*;
    $subroutine //= '';
    next
      if $subroutine eq '(eval)' && !defined $caller_frame->[CALLER_EVALTEXT];

    $module = _stable_package($module);
    push @frames,
      Sentry::Stacktrace::Frame->new(
        module                 => $module,
        abs_path               => $origin->abs_path($filename),
        filename               => $origin->filename($filename),
        line                   => $line,
        function               => _stable_function($enclosing),
        in_app                 => $origin->is_in_app($module, $filename),
        include_source_context => $self->include_source_context,
      );

    $enclosing = $subroutine eq '' ? undef : $subroutine
      if $subroutine ne '(eval)';
  }

  return grep { $self->frame_filter->($_) } @frames;
}

# Packages named after the encoded absolute path of a file, which would
# group the errors of every deploy directory anew: Plack::Util compiles a
# .psgi file into Plack::Sandbox::<path>, ModPerl::Registry, PerlRun and
# their subclasses scripts into ModPerl::ROOT::<handler class>::<path>
use constant _PATH_PACKAGE =>
  qr/\A(Plack::Sandbox|ModPerl::ROOT::\w+(?:::\w+)*)::\w+\z/;

sub _stable_package ($package) {
  return defined $package ? $package =~ s/${\_PATH_PACKAGE}/$1/r : undef;
}

sub _stable_function ($function) {
  my ($package, $name) = ($function // '') =~ /\A(.+)::(\w+)\z/
    or return $function;
  return _stable_package($package) . "::$name";
}

sub TO_JSON ($self) {
  return { frames => $self->frames };
}

1;
