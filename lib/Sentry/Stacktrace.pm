package Sentry::Stacktrace;
use Sentry::Base -base;

use Hash::Util                 qw(lock_hashref_recurse);
use Sentry::Stacktrace::Frame  ();
use Sentry::Stacktrace::Origin ();

# Indexes in caller() layout: [package, filename, line, subroutine, hasargs,
# wantarray, evaltext, is_require]. Also used by other modules handling
# caller frames.
use constant {
  CALLER_SUBROUTINE => 3,
  CALLER_EVALTEXT   => 6,
  CALLER_IS_REQUIRE => 7,
};

# The SDK's own frames (and those of helpers wrapping every call) are noise.
# Carp's would be the innermost frame of every croak and confess: the stack
# ends where they were called, as it does for die.
use constant _SDK_MODULES => qw(Mojolicious::Plugin::SentrySDK
  CGI::Application::Plugin::Sentry Plack::Middleware::SentrySDK
  Plack::Middleware::SentrySDK::Body);
use constant _NOISE_MODULES => lock_hashref_recurse({
  map { ($_ => 1) } _SDK_MODULES, qw(Class::MOP Carp CGI::Carp Try::Tiny) });
use constant _SDK_FILE =>
  qr{\A(?:Sentry/|${\ join '|', map { s{::}{/}gr . '\.pm\z' } _SDK_MODULES})};

# Frames in caller() layout, innermost first, like Mojo::Exception->frames
has caller_frames          => sub { [] };
has origin                 => sub { Sentry::Stacktrace::Origin->new };
has include_source_context => 1;

# Frames of the stack traces exception objects bring may name another
# package than that of the code (e.g. the one of the called subroutine):
# the SDK's frames are told by their file as well
has frame_filter => sub ($self) {
  my $sdk_files = $self->_sdk_files;
  return sub ($frame) {
    my $module = $frame->module // '';
    return !(exists _NOISE_MODULES->{$module}
      || $module =~ /\ASentry::/
      || exists $sdk_files->{ $frame->abs_path });
  };
};

sub _sdk_files ($self) {
  my $origin = $self->origin;
  return { map { ($origin->abs_path($INC{$_}) => 1) }
    grep { /${\_SDK_FILE}/ && defined $INC{$_} && !ref $INC{$_} } keys %INC };
}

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

    my $package = _stable_package($module);
    push @frames,
      Sentry::Stacktrace::Frame->new(
        module                 => _names_code($module) ? $package : undef,
        abs_path               => $origin->abs_path($filename),
        filename               => $origin->filename($filename),
        line                   => $line,
        function               => _stable_function($enclosing),
        in_app                 => $origin->is_in_app($package, $filename),
        include_source_context => $self->include_source_context,
      );

    $enclosing = $subroutine eq '' ? undef : $subroutine
      if $subroutine ne '(eval)';
  }

  return grep { $self->frame_filter->($_) } @frames;
}

# Packages named after the encoded absolute path of a file: Plack::Util
# compiles a .psgi file into Plack::Sandbox::<path>, ModPerl::Registry,
# PerlRun and their subclasses scripts into ModPerl::ROOT::<handler
# class>::<path>, CGI::Compile (Plack's CGI wrappers) into
# CGI::Compile::ROOT::<path>
use constant _PATH_PACKAGE =>
  qr/\A(Plack::Sandbox|(?:ModPerl|CGI::Compile)::ROOT(?:::\w+)*?)::\w+\z/;

# Sentry groups the frames of platform perl by module where they have one,
# else by the file's base name, never by line. A package shared by many
# files (main of every script, those named after a file's path, the
# template namespaces emptied by the template integrations) would merge the
# errors of all of them into one issue: their frames name only the file.
sub _names_code ($package) {
  return
       defined $package
    && length $package
    && $package ne 'main'
    && $package !~ _PATH_PACKAGE;
}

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

=encoding utf8

=head1 NAME

Sentry::Stacktrace - Internal: the stack trace of an exception or message

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Turns
frames in C<caller()> layout into the frames of a Sentry stack trace
(L<Sentry::Stacktrace::Frame>), outermost first, without the frames of the
SDK itself. See L<Sentry::SDK/"capture_exception"> and
L<Sentry::SDK/"attach_stacktrace">.

=cut
