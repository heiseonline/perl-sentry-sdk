package Sentry::Internal::Stacktrace::Origin;
use Sentry::Internal::Base -base;

use Config                    qw(%Config);
use Cwd                       ();
use File::Spec                ();
use List::Util                qw(any first);
use Sentry::Internal::Process ();

# Tells whether the code of a frame belongs to the application or to a
# library, and how to name its file.

# Detection touches the file system and is the same for every frame of the
# process
my $Library_dirs;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__, sub { undef $Library_dirs });

# Perl names files relative to the working directory it had when it loaded
# them ($0, relative @INC entries). The one at loading the SDK is the
# closest to that, also after the application changed it.
my $Start_dir = Cwd::getcwd();

# Code given with perl -e is the application's. Embedding interpreters
# (mod_perl) name their own outermost frame -e, too: then $0 is the
# server. Taken at loading, before applications set a process title.
my $Program = $0;

# What a file tells (see _file) follows from these three: they are taken
# by the constructor and cannot change, so that no answer remembered goes
# stale. library_dirs returns a copy.
has [qw(project_root program library_dirs)];
has in_app_include => (is => 'rw', default => sub { [] });
has in_app_exclude => (is => 'rw', default => sub { [] });

sub new ($class, @arguments) {
  my $self = $class->SUPER::new(@arguments);
  $self->{project_root} //= Cwd::getcwd();
  $self->{program}      //= $Program;
  $self->{library_dirs}
    = [($self->{library_dirs} // ($Library_dirs //= [_detect_library_dirs()]))
      ->@*
    ];
  return $self;
}

sub project_root ($self) { return $self->{project_root} }
sub program      ($self) { return $self->{program} }
sub library_dirs ($self) { return [$self->{library_dirs}->@*] }

# What a file tells is asked for every frame of every stack trace, and is
# the same each time: it is remembered per file, and forgotten now and
# then, as each string eval is a file of its own. Whether a relative name
# is an existing file is remembered, too.
use constant _MAX_REMEMBERED_FILES => 1000;

# Modules named by in_app_include/in_app_exclude override the location
sub is_in_app ($self, $module, $filename) {
  return 1 if _has_module_prefix($module, $self->in_app_include);
  return 0 if _has_module_prefix($module, $self->in_app_exclude);
  return $self->_file($filename)->{in_app};
}

# Templates are application code wherever the application keeps them
# (a template root apart from the code, shared by several checkouts): the
# project root does not tell. Only those shipped in a library are not.
sub is_template_in_app ($self, $name, $file) {
  return !!1 if _has_module_prefix($name, $self->in_app_include);
  return !!0 if _has_module_prefix($name, $self->in_app_exclude);
  return !defined $file || !defined $self->_file($file)->{library_dir};
}

# Relative names of existing files are made absolute; others (string eval,
# -e, templates) are no file at all
sub abs_path ($self, $filename) {
  return $self->_file($filename)->{abs_path}
    //= File::Spec->file_name_is_absolute($filename)
    ? $filename
    : _existing_abs($filename);
}

# Library files are named like their module (Mojo/Exception.pm), application
# files relative to the project root
sub filename ($self, $filename) {
  my $file = $self->_file($filename);
  return $file->{name}
    //= defined $file->{library_dir}
    ? File::Spec->abs2rel(_abs($filename), $file->{library_dir})
    : $file->{name_in_root} // $filename;
}

# For tests: what keeps memory bounded is not to be seen otherwise
sub remembered_files ($self) {
  return scalar keys(($self->{_files} // {})->%*);
}

sub _file ($self, $filename) {
  my $files = $self->{_files} //= {};
  my $file  = $files->{$filename};
  return $file if $file;

  %$files = () if keys %$files >= _MAX_REMEMBERED_FILES;
  return $files->{$filename} = $self->_facts_of($filename);
}

# What every question needs; the path and name are added when asked for
# (see abs_path and filename): the in-app rules ask about every file, e.g.
# of string evals, which have neither
sub _facts_of ($self, $filename) {
  my $library_dir = $self->_library_dir_of($filename);
  my $absolute    = File::Spec->file_name_is_absolute($filename);
  my $name_in_root;
  $name_in_root = $self->_name_in_root(_path($filename))
    if $absolute && !defined $library_dir;
  return {
    library_dir  => $library_dir,
    name_in_root => $name_in_root,

    # Relative names are either relative to an application lib directory
    # or no file at all (string eval, templates)
    in_app => $filename eq '-e' ? $self->program eq '-e'
    : defined $library_dir ? 0
    : !$absolute           ? 1
    :                        defined $name_in_root,
  };
}

# Perl names files by the path they were loaded by ($0, @INC entries,
# FindBin's real paths), which may lead through a symbolic link the
# project root does not, or the other way round (the working directory is
# a real path). Below the root directory, names stay absolute.
sub _name_in_root ($self, $path) {
  my $root = $self->_root // return undef;
  my ($below, $dir) = $self->_below($path, $root)->@* or return undef;
  return $root eq File::Spec->rootdir
    ? $path
    : File::Spec->abs2rel($below, $dir);
}

# [path, directory] as given, else as real paths, if the path is the
# directory or lies below it, else an empty one
sub _below ($self, $path, $dir) {
  return [$path, $dir] if _is_below($path, $dir);
  my ($real, $real_dir) = ($self->_real_file($path), $self->_real($dir));
  return
       defined $real
    && defined $real_dir
    && _is_below($real, $real_dir) ? [$real, $real_dir] : [];
}

sub _real_file ($self, $path) {
  my ($volume, $dir, $name) = File::Spec->splitpath($path);
  my $real_dir = $self->_real(File::Spec->catpath($volume, $dir, ''));
  return defined $real_dir ? File::Spec->catfile($real_dir, $name) : undef;
}

# Resolved once per directory, unlike the facts of files, which are
# forgotten now and then: after a deploy switched a symbolic link, the
# files of a process keep the place they were loaded from
sub _real ($self, $path) {
  my $real = $self->{_real} //= {};
  return $real->{$path} if exists $real->{$path};
  return $real->{$path} = Cwd::realpath($path);
}

sub _existing_abs ($filename) {
  my $path = _abs($filename);
  return -f $path ? $path : $filename;
}

# A path of the options: the file itself or any below the directory.
# Relative ones are relative to the project root. Compared as given, else
# by real paths, as files are to the project root.
sub is_at_or_below ($self, $filename, $path) {
  my $dir;
  if (File::Spec->file_name_is_absolute($path)) {
    $dir = _path($path);
  } else {
    my $root = $self->_root // return !!0;
    $dir = _path(File::Spec->catdir($root, $path));
  }
  return !!$self->_below(_path(_abs($filename)), $dir)->@*;
}

sub _library_dir_of ($self, $filename) {
  my $path = _path(_abs($filename));
  return first { _is_below($path, $_) } $self->{library_dirs}->@*;
}

# Perl's own and CPAN directories plus those of local::lib and Carton, which
# may live inside the project root. Most specific first, so that
# filenames are relative to the arch directory, not to its parent.
sub _detect_library_dirs () {
  my @config
    = grep { defined && length }
    @Config{
    qw(privlibexp archlibexp sitelibexp sitearchexp vendorlibexp vendorarchexp)
    };
  my @local
    = grep { !ref && m{(?:^|/)lib/perl5(?:/|$)|/(?:site|vendor)_perl(?:/|$)} }
    @INC;

  my %unique        = map  { (_path(_abs($_)) => 1) } @config, @local;
  my @longest_first = sort { length $b <=> length $a } keys %unique;
  return @longest_first;
}

sub _has_module_prefix ($module, $prefixes) {
  return 0 if !defined $module;
  return any { $module eq $_ || index($module, "${_}::") == 0 } $prefixes->@*;
}

sub _is_below ($path, $dir) {
  return $path eq $dir || index($path, $dir eq '/' ? '/' : "$dir/") == 0;
}

# Unknown if the working directory is gone: then nothing is below it
sub _root ($self) {
  my $root = $self->project_root;
  return defined $root ? _path(_abs($root)) : undef;
}

sub _abs ($file) {
  return File::Spec->rel2abs($file, $Start_dir);
}

sub _path ($file) {
  my $path = "$file";
  $path =~ s{(?<=.)/+\z}{};
  return $path;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace::Origin - Internal: application code or library

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Tells
whether the file of a stack trace frame belongs to the application or to a
library and how to name the file: relative to the project root or to its
library directory. See L<Sentry::SDK/"project_root"> and
L<Sentry::SDK/"in_app_include, in_app_exclude">.

=head1 FOR TESTS

=head2 remembered_files

How many files it remembers what they tell of, at most 1000.

=cut
