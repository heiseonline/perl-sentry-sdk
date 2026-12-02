package Sentry::Stacktrace;
use Mojo::Base -base, -signatures;

use Sentry::Stacktrace::Frame;
use Sentry::Stacktrace::Origin;

# Frames in the layout of caller(): [package, filename, line, subroutine],
# innermost first, like Mojo::Exception->frames
has caller_frames => sub { [] };
has origin        => sub { Sentry::Stacktrace::Origin->new };

# Frames of the SDK itself (and of helpers wrapping every call) are noise
has frame_filter => sub {
  sub ($frame) {
    ($frame->module // '') !~ m{
      ^(?: Sentry::.* | Mojolicious::Plugin::SentrySDK
         | CGI::Application::Plugin::Sentry | Class::MOP | CGI::Carp
         | Try::Tiny )$
    }x;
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
    push @frames, [@caller[0 .. 3]];
  }

  return $package->new(caller_frames => \@frames, @attributes);
}

# caller() reports the subroutine that was called at a location, Sentry wants
# the one containing it: that is the subroutine of the next outer frame.
# Eval blocks are skipped, their code belongs to the enclosing subroutine. An
# empty name hides the function (see Sentry::Integration::MojoTemplate).
sub _build_frames ($self) {
  my $origin = $self->origin;

  my (@frames, $enclosing);
  for my $caller_frame (reverse $self->caller_frames->@*) {
    my ($module, $filename, $line, $subroutine) = $caller_frame->@*;

    push @frames,
      Sentry::Stacktrace::Frame->new(
        module   => $module,
        abs_path => $filename,
        filename => $origin->filename($filename),
        line     => $line,
        function => $enclosing,
        in_app   => $origin->is_in_app($module, $filename),
      );

    $subroutine //= '';
    $enclosing = $subroutine eq '' ? undef : $subroutine
      if $subroutine ne '(eval)';
  }

  return grep { $self->frame_filter->($_) } @frames;
}

sub TO_JSON ($self) {
  return { frames => $self->frames };
}

1;
