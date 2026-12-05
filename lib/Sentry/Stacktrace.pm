package Sentry::Stacktrace;
use Sentry::Base -base;

use Hash::Util                 qw(lock_hashref_recurse);
use List::Util                 qw(any);
use Scalar::Util               qw(blessed);
use Sub::Util                  qw(set_subname subname);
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
use constant _HELPER_MODULES => qw(Class::MOP Carp CGI::Carp Try::Tiny);
use constant _NOISE_MODULES =>
  lock_hashref_recurse({ map { ($_ => 1) } _SDK_MODULES, _HELPER_MODULES });
use constant _HELPERS =>
  lock_hashref_recurse({ map { ($_ => 1) } _HELPER_MODULES });
use constant _SDK_FILE =>
  qr{\A(?:Sentry/|${\ join '|', map { s{::}{/}gr . '\.pm\z' } _SDK_MODULES})};

# Where the SDK's modules were loaded from: an application may have modules
# named Sentry::* (or files under a lib/Sentry/) of its own
use constant _SDK_LIB => __FILE__ =~ s{Sentry/Stacktrace\.pm\z}{}r;

# Packages of the SDK defined in the module of another one
use constant _SDK_INNER_PACKAGES =>
  { 'Sentry::Integration::Log4perl::Appender' =>
    'Sentry/Integration/Log4perl.pm', };

# The SDK's own code and helpers wrapping every call, judged by the package
# of a frame of the current stack
sub is_sdk_package ($package, $name) {
  return !!1 if exists _NOISE_MODULES->{$name};
  return !!0 if $name !~ /\ASentry::/;
  return _is_sdk_module(_SDK_INNER_PACKAGES->{$name}
      // ($name =~ s{::}{/}gr) . '.pm');
}

sub _is_sdk_module ($key) {
  my $file = $INC{$key};
  return defined $file && !ref $file && $file eq _SDK_LIB . $key;
}

# Of those, the helpers: an exception thrown in one (croak, CGI::Carp's
# die) is the application's, thrown where the helper was called
sub is_helper_package ($package, $name) {
  return exists _HELPERS->{$name};
}

# Sentry groups frames by function: the frames of all anonymous
# subroutines of a package look alike. Integrations name the application's
# callbacks they know by what they are for (a route, a run mode), which
# stays when the code is edited. Named ones keep their name, also those
# named already.
sub name_anonymous_sub ($package, $code, $name) {
  return if ref $code ne 'CODE';
  my ($code_package) = subname($code) =~ /\A(.*)::__ANON__\z/s or return;
  set_subname("${code_package}::$name", $code);
  return;
}

# Frames in caller() layout, innermost first, like Mojo::Exception->frames
has caller_frames          => sub { [] };
has origin                 => sub { Sentry::Stacktrace::Origin->new };
has include_source_context => 1;

# Paths (see Sentry::Stacktrace::Origin->is_at_or_below) and regexes of
# files whose source is not sent
has source_context_exclude => sub { [] };

# The variables of frames, see Sentry::Stacktrace::LocalVariables
has local_variables => undef;

# Frames of the stack traces exception objects bring may name another
# package than that of the code (e.g. the one of the called subroutine):
# the SDK's frames are told by their file as well
has frame_filter => sub ($self) {
  my $sdk_files = $self->_sdk_files;
  return sub ($frame) {
    my $module   = $frame->module // '';
    my $abs_path = $frame->abs_path;
    return !(__PACKAGE__->is_sdk_package($module)
      || (defined $abs_path && exists $sdk_files->{$abs_path}));
  };
};

sub _sdk_files ($self) {
  my $origin = $self->origin;
  return { map { ($origin->abs_path($INC{$_}) => 1) }
    grep { /${\_SDK_FILE}/ && _is_sdk_module($_) } keys %INC };
}

# Sentry's order: outermost first
has frames => sub ($self) { [$self->_build_frames] };

# The current stack as seen by the calling subroutine: the innermost frame is
# the place where it was called
sub from_caller ($package, @attributes) {
  return $package->new(caller_frames => _frames(2), @attributes);
}

# Its frames only, in caller() layout: for the die handler, at every die
sub frames_from_caller ($package) {
  return _frames(2);
}

# The frames from caller($level) of this on. Whole, as caller() returns
# them: copying a slice costs more than calling it.
sub _frames ($level) {
  my @frames;
  while (my @caller = caller $level++) {
    push @frames, \@caller;
  }
  return \@frames;
}

# Integrations that know code the frames of perl misname (template code
# compiled into a namespace of its own), by name of the integration: a code
# reference asked once per stack trace, returning undef or one that returns
# a frame (caller() layout) as it should be, a copy if it differs. Applied
# when frames are built, so that frames recorded earlier (the die
# handler's, those of exception objects) stay as they were.
my %Frame_rewriters;

sub set_frame_rewriter ($package, $name, $rewriter) {
  $Frame_rewriters{$name} = $rewriter;
  return;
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

  # Innermost first, as the variables were taken: the outer frames of a
  # recursion beyond those taken have none
  my %variables_at;
  push $variables_at{ _place($_->@[0, 1]) }->@*, $_->[2]
    for ($self->local_variables // [])->@*;
  my @variables = map {
    _is_eval_block($_)
      ? undef
      : shift(($variables_at{ _place($_->@[1, 2]) } // [])->@*)
  } $self->caller_frames->@*;

  my @rewriters = grep {defined}
    map { $Frame_rewriters{$_}->() } sort keys %Frame_rewriters;
  my (@frames, $enclosing, $outer);
  for my $caller_frame (reverse $self->caller_frames->@*) {
    my $vars  = pop @variables;
    my $frame = $caller_frame;
    $frame = $_->($frame) for @rewriters;
    my ($module, $filename, $line, $subroutine) = $frame->@*;
    $subroutine //= '';
    next if _is_eval_block($caller_frame);

    my $package = _stable_package($module);
    my ($abs_path, $name)
      = _is_template_file($filename)
      ? ($filename->path, $filename->name)
      : ($origin->abs_path($filename), $origin->filename($filename));

    push @frames,
      Sentry::Stacktrace::Frame->new(
        module   => _names_code($module) ? $package : undef,
        abs_path => $abs_path,
        filename => $name,
        line     => $line,
        function => _function($enclosing, $outer),
        in_app   => _is_template_file($filename)
        ? $origin->is_template_in_app($package, $abs_path)
        : $origin->is_in_app($package, $filename),
        include_source_context => $self->_includes_source_of($abs_path),
        vars                   => $vars,
      );

    ($outer, $enclosing) = ($enclosing, $subroutine eq '' ? undef : $subroutine)
      if $subroutine ne '(eval)';
  }

  return grep { $self->frame_filter->($_) } @frames;
}

sub _includes_source_of ($self, $abs_path) {
  return !!0 if !$self->include_source_context;
  my $origin = $self->origin;
  return !
    any { ref $_ ? $abs_path =~ $_ : $origin->is_at_or_below($abs_path, $_) }
    $self->source_context_exclude->@*;
}

sub _is_template_file ($filename) {
  return blessed $filename
    && $filename->isa('Sentry::Stacktrace::TemplateFile');
}

sub _is_eval_block ($caller_frame) {
  return ($caller_frame->[CALLER_SUBROUTINE] // '') eq '(eval)'
    && !defined $caller_frame->[CALLER_EVALTEXT];
}

# Frames of exceptions with a stack trace of their own are not those the die
# handler saw: they are matched by their place, outermost first
sub _place ($file, $line) {
  return "$file\0" . ($line // '');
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

# Moose's method modifiers are all named Class::MOP::Class:::around (or
# before, after); the method they wrap is called through the wrapper
# Class::_wrapped_method
sub _function ($function, $outer) {
  if (($function // '') =~ /\AClass::MOP::Class:::(around|before|after)\z/) {
    my $modifier = $1;
    return _stable_function("$1::$2") . " ($modifier)"
      if ($outer // '') =~ /\A(.+)::_wrapped_(\w+)\z/;
  }
  return _stable_function($function);
}

# The package is the longest run of identifiers before "::": names may hold
# other characters (Try::Tiny's "try {...} ", routes named by
# Mojolicious::Plugin::SentrySDK)
sub _stable_function ($function) {
  my ($package, $name) = ($function // '') =~ /\A(\w+(?:::\w+)*)::(.+)\z/s
    or return $function;
  return _stable_package($package) . "::$name";
}

# The stack trace as sent
sub to_payload ($self) {
  return { frames => [map { $_->to_payload } $self->frames->@*] };
}

sub TO_JSON ($self) {
  return $self->to_payload;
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
