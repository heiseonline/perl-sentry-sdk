package Sentry::Internal::Stacktrace;
use Sentry::Internal::Base -base;

use Carp                                 qw(croak);
use List::Util                           qw(any);
use Hash::Util::FieldHash                qw(fieldhash);
use B                                    ();
use Scalar::Util                         qw(blessed);
use Sub::Util                            qw(subname);
use Sentry::DataScrubber                 ();
use Sentry::Instrumentation::Patcher     ();
use Sentry::Internal::Stacktrace::Frame  ();
use Sentry::Internal::Stacktrace::Origin ();
use Sentry::Internal::Process            ();
use Sentry::Internal::JSON               qw(true);

# Indexes in caller() layout: [package, filename, line, subroutine, hasargs,
# wantarray, evaltext, is_require]. Also used by other modules handling
# caller frames.
use constant {
  CALLER_SUBROUTINE => 3,
  CALLER_EVALTEXT   => 6,
  CALLER_IS_REQUIRE => 7,
};

use constant { SDK_CODE => 'sdk', HELPER_CODE => 'helper', };

# The SDK's own frames (and those of helpers wrapping every call) are noise.
# Packages outside the namespace Sentry:: are registered by the code that
# knows them (see register_frame_filter): package => { kind, catches, dies }.
my %Frame_filters;

# Exception objects with a trace of their own may name another package for
# a frame of the SDK, so its files are filtered, too
my %Sdk_files;

# The subroutines frameworks call through glue of their own, see
# register_frame_filter
my %Layer_entries;

sub register_frame_filter ($package, $name, %how) {
  my ($kind, $file, $layer) = delete @how{qw(kind file layer)};
  croak "Unknown kind of code: ${\ ($kind // 'none')}"
    if !defined $kind || ($kind ne SDK_CODE && $kind ne HELPER_CODE);
  $file //= (caller)[1] if $kind eq SDK_CODE;
  my %roles = map { ($_ => !!delete $how{$_}) } qw(catches dies);
  croak 'Unknown arguments of register_frame_filter: ' . join ', ',
    sort keys %how
    if %how;
  croak 'Only code of the SDK has a file to filter'
    if defined $file && $kind ne SDK_CODE;
  croak 'The layer of a package is a list of its subroutines'
    if defined $layer && ref $layer ne 'ARRAY';
  croak 'Only code of the SDK is a layer' if $layer && $kind ne SDK_CODE;

  $Frame_filters{$name}         = { kind => $kind, %roles };
  $Sdk_files{$file}             = 1 if defined $file;
  $Layer_entries{"${name}::$_"} = 1 for ($layer // [])->@*;
  return;
}

# Packages whose string evals compile the application's templates (e.g.
# Template::Document without FILE_INFO): their code is the application's,
# though a library compiled it. See register_template_package.
my %Template_packages;

sub register_template_package ($package, $name) {
  $Template_packages{$name} = 1;
  return;
}

# Helpers of Perl itself and of its ecosystem, which no integration owns:
# exceptions thrown in Carp or CGI::Carp are their caller's, Try::Tiny calls
# catch blocks from frames of its own (see Sentry::Internal::Stacktrace::Registry),
# Moose's method modifiers wrap the methods they modify (see _function)
__PACKAGE__->register_frame_filter($_->@*)
  for ['Carp', kind => HELPER_CODE, dies => 1],
  ['CGI::Carp',  kind => HELPER_CODE, dies    => 1],
  ['Try::Tiny',  kind => HELPER_CODE, catches => 1],
  ['Class::MOP', kind => HELPER_CODE];

# Where the SDK's modules were loaded from: an application may have modules
# named Sentry::* (or files under a lib/Sentry/) of its own
use constant _SDK_LIB => __FILE__ =~ s{Sentry/Internal/Stacktrace\.pm\z}{}r;

# Packages of the SDK defined in the module of another one
use constant _SDK_INNER_PACKAGES =>
  { 'Sentry::Integration::Log4perl::Appender' =>
    'Sentry/Integration/Log4perl.pm', };

# The SDK's own code and helpers wrapping every call, judged by the package
# of a frame of the current stack
sub is_sdk_package ($package, $name) {
  return exists $Frame_filters{$name} || _is_own_package($name);
}

# A file of %INC (Sentry/Scope.pm) that is a module of the SDK, not one of
# the application named like it
sub is_sdk_module ($package, $key) {
  return $key =~ m{\ASentry/} && _is_sdk_module($key);
}

sub _is_sdk_module ($key) {
  my $file = $INC{$key};
  return defined $file && !ref $file && $file eq _SDK_LIB . $key;
}

# The SDK's own code, without the helpers
sub _is_own_package ($name) {
  my $filter = $Frame_filters{$name};
  return $filter->{kind} eq SDK_CODE if $filter;
  return $name =~ /\ASentry::/
    && _is_sdk_module(_SDK_INNER_PACKAGES->{$name}
      // ($name =~ s{::}{/}gr) . '.pm');
}

# A frame (caller() layout) the stack would lack without the SDK: a call
# made by the SDK's code, its wrappers in the wrapped packages included, or
# the framework's call of a layer of the SDK (see register_frame_filter),
# made by glue the framework has for the layer only
sub is_sdk_call ($package, $frame) {
  my ($caller_package, $file, $subroutine) = $frame->@[0, 1, CALLER_SUBROUTINE];
  return
       _is_own_package($caller_package                         // '')
    || Sentry::Instrumentation::Patcher::is_wrapper_file($file // '')
    || exists $Layer_entries{ $subroutine                      // '' };
}

# A call of the SDK's API by name (e.g. Sentry::SDK->configure_scope), not
# of a wrapper, a callback or a hook the SDK installed: those are anonymous,
# in an integration, or in an adapter outside Sentry:: (e.g. the methods of
# Sentry::Internal::Plack::Body, which wraps a response body)
sub _calls_sdk_api ($frame) {
  my ($package, $name)
    = ($frame->[CALLER_SUBROUTINE] // '') =~ /\A(Sentry::.+)::([^:]+)\z/s
    or return !!0;
  return
       $name ne '__ANON__'
    && $package !~ /\ASentry::Integration::/
    && _is_own_package($package);
}

# The stack as without the SDK: each run of its calls (see is_sdk_call) is
# folded into the next outer frame, which keeps the place, the
# application's call into the SDK, and takes the called subroutine (and
# its arguments) from the run's innermost frame. Unlike a wrapper's own
# name, that is the one the application called (e.g. CGI::Application's
# run).
#
# Runs stay as they are where the application called the SDK's API (a
# callback the SDK called back is not the API function's) and where no
# frame of the application is outside (code the SDK runs at exit).
#
# $frame_at->($i) returns the frame $i (caller() layout), innermost first,
# or undef past the outermost. Returns an iterator of the visible frames,
# innermost first: the indexes of the frames with the place and with the
# subroutine.
sub visible_frames ($package, $frame_at) {
  my ($index, $kept_until) = (0, 0);
  return sub {
    if ($index < $kept_until) {
      my $kept = $index++;
      return ($kept, $kept);
    }

    my $run;
    while (my $frame = $frame_at->($index)) {
      my $at = $index++;
      if (!$package->is_sdk_call($frame) && !_is_relayed($frame_at->($index)))
      {
        return ($at, $run // $at) if !defined $run || !_calls_sdk_api($frame);
        last;
      }
      $run //= $at;
    }
    return if !defined $run;

    ($kept_until, $index) = ($index, $run + 1);
    return ($run, $run);
  };
}

# A call made by one of the SDK's relays, from the application's statement
# (see Sentry::Instrumentation::Patcher's _from_statement): it names the
# application's place, but would not be on the stack without the SDK
sub _is_relayed ($outer) {
  return !!$outer
    && Sentry::Instrumentation::Patcher::is_relay($outer->[CALLER_SUBROUTINE]
      // '');
}

# Of those, the helpers: an exception thrown in one (croak, CGI::Carp's
# die) is the application's, thrown where the helper was called
sub is_helper_package ($package, $name) {
  my $filter = $Frame_filters{$name};
  return !!($filter && $filter->{kind} eq HELPER_CODE);
}

# Helpers calling the application's catch blocks from frames of their own
# (Try::Tiny)
sub is_catching_package ($package, $name) {
  return !!($Frame_filters{$name} // {})->{catches};
}

# Helpers whose calls are part of a die (croak rethrows its argument)
sub is_dying_package ($package, $name) {
  return !!($Frame_filters{$name} // {})->{dies};
}

# Sentry groups frames by function: the frames of all anonymous
# subroutines of a package look alike. Integrations name the application's
# callbacks they know by what they are for (a route, a run mode), which
# stays when the code is edited. Named ones keep their name, also those
# named already. The name is the SDK's: caller() and the application's
# stack traces keep showing __ANON__. caller() tells the subroutine of a
# frame by its name only, so its frames are told by the statements in it.
#
# Closures of one subroutine share its code (optree): it is named once, the
# first time, so that run modes named per request add nothing.
my %Named_code;          # address of the code => 1
my %Named_statements;    # "file\0line" => {package => {name => 1}}

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__ . ' anonymous names',
  sub { %Named_statements = %Named_code = () }
);

sub name_anonymous_sub ($package, $code, $name) {
  return
    if ref $code ne 'CODE'
    || defined Sentry::Instrumentation::Patcher::wrapped_method($code);
  my ($code_package) = subname($code) =~ /\A(.*)::__ANON__\z/s or return;
  return if $Named_code{ ${ B::svref_2object($code)->ROOT } }++;
  $Named_statements{$_}{$code_package}{"${code_package}::$name"} = 1
    for _statements($code);
  return;
}

# The places ("file\0line") of the statements of $code, not of the
# subroutines declared in it
sub _statements ($code) {
  my %statements;
  my @ops = B::svref_2object($code)->ROOT;
  while (defined(my $op = shift @ops)) {
    next                                            if !$$op;
    $statements{ $op->file . "\0" . $op->line } = 1 if $op->isa('B::COP');
    next if !($op->flags & B::OPf_KIDS);
    for (my $kid = $op->first; $$kid; $kid = $kid->sibling) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
      push @ops, $kid;
    }
  }
  return keys %statements;
}

# The name an integration gave the anonymous subroutine $subroutine (as
# caller() names it) running the statement at $file and $line; undef if
# none or several could
sub _anonymous ($subroutine, $file, $line) {
  my ($package) = $subroutine =~ /\A(.*)::__ANON__\z/s or return undef;
  my $names = ($Named_statements{"$file\0$line"} // return undef)->{$package}
    // return undef;
  return keys $names->%* == 1 ? (keys $names->%*)[0] : undef;
}

# The fully qualified name the code was declared with; undef for anonymous
# subroutines
sub declared_name ($package, $code) {
  return undef if ref $code ne 'CODE';
  my $name = subname($code);
  return $name =~ /::__ANON__\z/ ? undef : $name;
}

# Frames in caller() layout, innermost first, like Mojo::Exception->frames
has caller_frames => (is => 'lazy', default => sub { [] });
has origin =>
  (is => 'lazy', default => sub { Sentry::Internal::Stacktrace::Origin->new });
has include_source_context => (default => 1);

# Paths (see Sentry::Internal::Stacktrace::Origin->is_at_or_below) and regexes of
# files whose source is not sent
has source_context_exclude => (is => 'lazy', default => sub { [] });

# What scrubs the source context of its frames (Sentry::DataScrubber)
has source_scrubber =>
  (is => 'lazy', default => sub { Sentry::DataScrubber->new });

# The variables of frames, see Sentry::Internal::Stacktrace::LocalVariables
has local_variables => (is => 'rw');

# https://develop.sentry.dev/sdk/foundations/transport/event-payloads/stacktrace/:
# the stack of a capture, not of an error (e.g. of a failed HTTP request)
has snapshot => (is => 'rw', default => !!0);

# Frames of the stack traces exception objects bring may name another
# package than that of the code (e.g. the one of the called subroutine):
# the SDK's frames are told by their file as well
has frame_filter => (
  is      => 'lazy',
  default => sub ($self) {
    my $sdk_files = $self->_sdk_files;
    return sub ($frame) {
      my $module   = $frame->module // '';
      my $abs_path = $frame->abs_path;
      return !(__PACKAGE__->is_sdk_package($module)
        || (defined $abs_path && exists $sdk_files->{$abs_path}));
    };
  }
);

# The same for every stack trace until modules are loaded or registered:
# built per error, it took a file test per module of the SDK when it was
# loaded through a relative @INC (perl -Ilib, Carton's -Ilocal/lib/perl5).
# Paths are absolute to the working directory Sentry::Internal::Stacktrace::Origin
# was loaded in, whatever the origin.
{
  my ($paths, $built_for) = ({}, q{});

  sub _sdk_files ($self) {
    my $state = keys(%INC) . q{ } . keys %Sdk_files;
    return $paths if $state eq $built_for;

    my $origin = $self->origin;
    my @files  = (
      keys %Sdk_files,
      map { $INC{$_} } grep { __PACKAGE__->is_sdk_module($_) } keys %INC
    );
    ($paths, $built_for)
      = ({ map { ($origin->abs_path($_) => 1) } @files }, $state);
    return $paths;
  }
}

# Sentry's order: outermost first. Of a deeper stack (a recursion), the
# outermost and innermost frames, as the spec recommends: the event must
# not get too big to be accepted.
use constant _MAX_FRAMES_EACH_END => 500;

has frames => (
  is      => 'lazy',
  default => sub ($self) {
    my @frames = $self->_build_frames;
    splice @frames, _MAX_FRAMES_EACH_END, -_MAX_FRAMES_EACH_END
      if @frames > 2 * _MAX_FRAMES_EACH_END;
    return \@frames;
  }
);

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
#
# caller() walks the stack from the top for each level, so taking every
# frame costs the square of the depth: seconds for a recursion tens of
# thousands deep. Of a stack deeper than 2000 frames, only the 1000 at
# each end are taken, more than a stack trace keeps (see frames); how many
# were left out is remembered for heights (see omitted_frames). A rethrow
# is told from the outer end (see Sentry::Internal::Stacktrace::Registry):
# one more than 1000 frames deep passes for a new throw.
use constant _MAX_CALLER_FRAMES_EACH_END => 1000;

fieldhash my %Omitted;

sub _frames ($level) {
  my @frames;
  while (@frames < 2 * _MAX_CALLER_FRAMES_EACH_END
    && (my @caller = caller $level++)) {
    push @frames, \@caller;
  }
  return \@frames if !defined caller $level;

  my $end = _end_of_stack($level + 1) - 1;    # a level deeper there
  splice @frames, _MAX_CALLER_FRAMES_EACH_END;
  $Omitted{ \@frames } = [_MAX_CALLER_FRAMES_EACH_END, $end - $level];
  $level = $end - _MAX_CALLER_FRAMES_EACH_END;
  while (my @caller = caller $level++) {
    push @frames, \@caller;
  }
  return \@frames;
}

# The first level beyond the stack, $level being on it: found by doubling
# and halving, as each level asked for walks the stack
sub _end_of_stack ($level) {
  my ($on, $off) = ($level, $level + 1);
  ($on, $off) = ($off, 2 * $off) while defined caller $off;
  while ($off - $on > 1) {
    my $middle = int(($on + $off) / 2);
    defined caller $middle ? ($on = $middle) : ($off = $middle);
  }
  return $off;
}

# Frames of a deep stack (see _frames): [index, count] if count frames
# were left out before the frame at index, else undef. Copies of the list
# know nothing of it.
sub omitted_frames ($package, $frames) {
  return $Omitted{$frames};
}

# How many frames the stack has from the frame at $index out, those left
# out included
sub height ($package, $frames, $index) {
  my ($at, $count) = ($Omitted{$frames} // [0, 0])->@*;
  return $frames->@* - $index + ($index < $at ? $count : 0);
}

# The frames from the outermost to the eval catching an exception thrown
# with $frames on the stack: 0 if none catches it and it ends the program,
# undef if the stack shows none of the eval perl tells of. $^S is undef
# while perl compiles, also inside an eval; then only the stack tells.
# BEGIN blocks look like an eval BLOCK in it.
sub catching_height ($package, $frames) {
  return 0 if defined $^S && !$^S;

  for my $index (0 .. $frames->$#*) {
    my $frame = $frames->[$index];
    next
      if $frame->[CALLER_SUBROUTINE] ne '(eval)' || $frame->[CALLER_IS_REQUIRE];
    return $package->height($frames, $index)
      if defined $frame->[CALLER_EVALTEXT]
      || !$index
      || $frames->[$index - 1][CALLER_SUBROUTINE] !~ /::BEGIN\z/;
  }
  return $^S ? undef : 0;
}

# Packages libraries compile closures into, by the module of the library
# (see _stable_package): their code is that library's unless generated for
# a declaration
use constant _SANDBOXES => {
  'Eval::Closure::Sandbox'  => 'Eval/Closure.pm',
  'Eval::TypeTiny::Sandbox' => 'Eval/TypeTiny.pm',
};

# Integrations that know code the frames of perl misname (template code
# compiled into a namespace of its own), by name of the integration: a code
# reference asked once per stack trace, returning undef or one that returns
# the frames (caller() layout, innermost first) as they should be: as many,
# in the same order, a copy of each that differs. The whole stack, as
# whether a frame is a template's may show in the frames around it.
# Applied when frames are built, so that frames recorded earlier (the die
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
  my $rewritten = $self->caller_frames;
  for my $rewriter (@rewriters) {
    my $frames = $rewriter->($rewritten);
    $rewritten = $frames
      if ref $frames eq 'ARRAY' && $frames->@* == $rewritten->@*;
  }

  # The function of the frame next to frames left out (see _frames) is
  # named by them: it is left out, too
  my $index    = $self->caller_frames->@*;
  my $boundary = ($Omitted{ $self->caller_frames } // [0])->[0] - 1;

  my (@frames, $enclosing, $outer, $eval_in_app);
  for my $caller_frame (reverse $self->caller_frames->@*) {
    $index--;
    my $vars  = pop @variables;
    my $frame = $rewritten->[$index];
    my ($module, $filename, $line, $subroutine) = $frame->@*;
    $subroutine //= '';
    next if _is_eval_block($caller_frame);

    my $function = _function(
      defined $enclosing && $enclosing =~ /::__ANON__\z/
      ? _anonymous($enclosing, $filename, $line) // $enclosing
      : $enclosing,
      $outer
    );
    my $location
      = $self->_location($module, $filename, $line, $function, $eval_in_app);

    # The code an eval string runs belongs to the code running it
    $eval_in_app = $location->{in_app}
      if $subroutine eq '(eval)' && defined $caller_frame->[CALLER_EVALTEXT];

    # The framework's glue calling a layer of the SDK, which would not be
    # on the stack without it (see register_frame_filter), as in the stack
    # traces of the application (see Sentry::Integration::HiddenFrames)
    push @frames,
      Sentry::Internal::Stacktrace::Frame->new(
        %$location,
        function        => $function,
        vars            => $vars,
        source_scrubber => $self->source_scrubber,
      )
      if !exists $Layer_entries{$subroutine}
      && $index != $boundary
      && !Sentry::Instrumentation::Patcher::is_relay($enclosing // '');

    ($outer, $enclosing) = ($enclosing, $subroutine eq '' ? undef : $subroutine)
      if $subroutine ne '(eval)';
  }

  return grep { $self->frame_filter->($_) } @frames;
}

# Where the code of a frame is, and whether it is the application's: the
# attributes of its Sentry::Internal::Stacktrace::Frame but the function
sub _location ($self, $module, $filename, $line, $function, $eval_in_app) {
  my ($declared_in, $declared_at) = _declaration($filename);
  return $self->_declaration_location($declared_in, $declared_at,
    _package_of($function))
    if defined $declared_in;

  my $origin  = $self->origin;
  my $package = _stable_package($module);
  my $sandbox = _SANDBOXES->{ $package // '' };
  my $eval    = _eval_file($filename);
  my ($abs_path, $name)
    = _is_template_file($filename) ? ($filename->path, $filename->name)
    : defined $eval ? ($filename, _eval_name($filename))
    :   ($origin->abs_path($filename), $origin->filename($filename));
  my $in_app
    = _is_template_file($filename)
    ? $origin->is_template_in_app($package, $abs_path)
    : defined $sandbox ? _is_sandbox_in_app($origin, $package, $sandbox)
    : defined $eval
    ? _is_eval_in_app($origin, $package, $eval, $function, $eval_in_app)
    : $origin->is_in_app($package, $filename);

  # The engine rendered the file, which is read whatever its name
  my $rendered = _is_template_file($filename) && $filename->rendered;
  return {
    module                 => _names_code($module) ? $package : undef,
    abs_path               => $abs_path,
    filename               => $name,
    line                   => $line,
    in_app                 => $in_app,
    is_template            => $rendered,
    include_source_context => !defined $eval
      && !defined $sandbox
      && $self->_includes_source_of($abs_path),
  };
}

# Generated code is the declaration's (a constructor's that of
# make_immutable), of the class it was generated for, which may have the
# declaration from a role: its source is in that file. The function names
# the class; the sandbox package does not
sub _declaration_location ($self, $file, $line, $class) {
  my $origin   = $self->origin;
  my $abs_path = $origin->abs_path($file);
  return {
    module                 => _names_code($class) ? $class : undef,
    abs_path               => $abs_path,
    filename               => $origin->filename($file),
    line                   => $line,
    in_app                 => $origin->is_in_app($class, $file),
    include_source_context => $self->_includes_source_of($abs_path),
  };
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
    && $filename->isa('Sentry::Internal::Stacktrace::TemplateFile');
}

# Code of a string eval: perl names its file "(eval N)", or with the
# debugger's flags "(eval N)[FILE:LINE]". Returns that FILE, or '' if
# unnamed; undef for other files.
sub _eval_file ($filename) {
  return undef if ref $filename;
  my ($file) = $filename =~ /\A\(eval [0-9]+\)(?:\[(.*):[0-9]+\])?\z/s
    or return undef;
  return $file // '';
}

# Perl counts string evals: the number depends on what ran before, Sentry
# would group by it where the frame has no module
sub _eval_name ($filename) {
  return $filename =~ s/\(eval [0-9]+\)/(eval)/gr;
}

# Code generated for a declaration names the place of the declaration in
# its file name ("#line" directive): Class::MOP's "reader My::Class::x
# (defined at FILE line N)", Moose's delegations' "... (attribute declared
# in FILE at line N)". Returns FILE and N, or nothing; Class::MOP names an
# unknown file "<unknown file>".
sub _declaration ($filename) {
  return () if ref $filename;
  my ($defined_in, $declared_in, $line)
    = $filename
    =~ /\((?:defined at (.+) line|attribute declared in (.+) at line) ([0-9]+)\)\z/s
    or return ();
  my $file = $defined_in // $declared_in;
  return $file eq '<unknown file>' ? () : ($file, $line);
}

sub _is_sandbox_in_app ($origin, $package, $module) {
  my $loaded = $INC{$module};
  return
    defined $loaded && !ref $loaded && $origin->is_in_app($package, $loaded);
}

# Application code if the code that compiled it is: the file in its name,
# else the file of its package where the eval ran as the package was loaded
# (HTTP::Tiny makes get and friends so), else that of the package of its
# subroutine (Moo compiles accessors into a package of its own), else the
# code running the eval on the stack ($enclosing, undef if none), else, as
# any file perl names relatively, the application's.
sub _is_eval_in_app ($origin, $package, $file, $function, $enclosing) {
  return $origin->is_in_app($package, $file) if length $file;
  return !!1 if defined $package && $Template_packages{$package};
  for my $owner (grep { defined && $_ ne 'main' } $package,
    _package_of($function)) {
    my $loaded = $INC{ ($owner =~ s{::}{/}gr) . '.pm' };
    return $origin->is_in_app($owner, $loaded)
      if defined $loaded && !ref $loaded;
  }
  return $enclosing // !!1;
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

# Packages whose names differ between processes, each with the part that
# stays: Eval::Closure's sandboxes and Class::MOP's anonymous classes and
# roles (METACLASS::__ANON__::SERIAL::N, e.g. of roles applied to objects),
# numbered in the order they are made; Mojolicious's proxy classes of helper
# namespaces (the methods of $c->helpers, of "reply" in
# $c->reply->exception), named after the MD5 of the namespace and the
# renderer's address. The namespace is lost; the helper itself is the next
# frame.
use constant _UNSTABLE_PACKAGES => (
  qr/\A(Eval::Closure::Sandbox)_[0-9]+\z/,
  qr/\A(\w+(?:::\w+)*::__ANON__::SERIAL)::[0-9]+\z/,
  qr/\A(Mojolicious::Renderer::Helpers)::[0-9a-f]{32}\z/,
);

sub _stable_package ($package) {
  return undef if !defined $package;
  $package =~ s/$_/$1/ for _PATH_PACKAGE, _UNSTABLE_PACKAGES;
  return $package;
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
  my ($package, $name) = _split_function($function) or return $function;
  return _stable_package($package) . "::$name";
}

sub _split_function ($function) {
  return ($function // '') =~ /\A(\w+(?:::\w+)*)::(.+)\z/s;
}

sub _package_of ($function) {
  my ($package) = _split_function($function);
  return $package;
}

# The stack trace as sent
sub to_payload ($self) {
  return {
    frames => [map { $_->to_payload } $self->frames->@*],
    $self->snapshot ? (snapshot => true) : (),
  };
}

sub TO_JSON ($self) {
  return $self->to_payload;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace - Internal: the stack trace of an exception or message

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Turns
frames in C<caller()> layout into the frames of a Sentry stack trace
(L<Sentry::Internal::Stacktrace::Frame>), outermost first, without the frames of the
SDK itself. See L<Sentry::SDK/"capture_exception"> and
L<Sentry::SDK/"attach_stacktrace">.

=head1 METHODS FOR INTEGRATIONS

=head2 register_frame_filter

  Sentry::Internal::Stacktrace->register_frame_filter('Try::Tiny',
    kind => Sentry::Internal::Stacktrace::HELPER_CODE, catches => 1);
  Sentry::Internal::Stacktrace->register_frame_filter(__PACKAGE__,
    kind => Sentry::Internal::Stacktrace::SDK_CODE, file => __FILE__);

Leaves the frames of a package out of stack traces. The packages of the
namespace C<Sentry::> the SDK loaded are left out anyway; others are
registered by the code that knows them:

=over

=item C<kind =E<gt> SDK_CODE>

Code of the SDK outside that namespace (e.g. its Mojolicious plugin). Its
C<file> (by default the caller's) is filtered, too: frames of stack traces
exception objects bring may name another package for it.

=item C<kind =E<gt> HELPER_CODE>

Helpers wrapping calls of the application (e.g. L<Carp>): an exception
thrown in one is the application's, thrown where the helper was called.
C<catches>: it calls catch blocks from frames of its own (L<Try::Tiny>);
C<dies>: calling it is part of a die (C<croak $error> rethrows C<$error>).

=item C<layer =E<gt> [qw(call)]>

With C<SDK_CODE>: the subroutines a framework calls in front of the
application's code through glue of its own (a middleware's C<call>, hooks).
Without the SDK neither would be on the stack: the frame of the glue is
left out of stack traces, see L</"is_sdk_call">.

=back

=head2 register_template_package

  Sentry::Internal::Stacktrace->register_template_package('Template::Document');

For integrations of template engines that compile templates with string
evals into a package of their own: frames of such code (perl names their
file C<(eval N)>) are application code, the template being the
application's. Code of other string evals is application code if the code
that compiled it is: the file in the frame's name (C<(eval N)[FILE:LINE]>),
else the file of the frame's package, if loaded (a library making
subroutines with one as it loads, e.g. L<HTTP::Tiny>), else the code
running the eval, if on the stack. Such frames have no source lines.

=head2 is_sdk_call

  Sentry::Internal::Stacktrace->is_sdk_call([caller $i]);

Whether a frame in C<caller()> layout would be missing without the SDK: a
call made by the SDK's code (including its wrappers in the packages they
wrap) or a call of a C<layer>.

=head2 visible_frames

  my $next = Sentry::Internal::Stacktrace->visible_frames(sub ($i) { $frames[$i] });
  while (my ($place, $subroutine) = $next->()) { ... }

The frames of a stack as without the SDK, innermost first, lazily: each run
of SDK calls is folded into the next outer frame, which keeps its place
(file, line, package, warnings) and takes the subroutine, its arguments and
context from the run's innermost frame. Runs entered by a call of the
SDK's API by name and runs at the outermost frame stay. Returns the indexes
of the two frames, the same one for frames that stay as they are. Used by
L<Sentry::Integration::HiddenFrames>.

=head2 is_sdk_package, is_helper_package, is_catching_package, is_dying_package

  Sentry::Internal::Stacktrace->is_helper_package($package);

What is registered of a package; C<is_sdk_package> is true for helpers,
too.

=head2 is_sdk_module

  Sentry::Internal::Stacktrace->is_sdk_module('Sentry/Scope.pm');

Whether a key of C<%INC> is a module of the SDK, loaded from the SDK's
directory, and not one of the application under C<Sentry::>.

=cut
