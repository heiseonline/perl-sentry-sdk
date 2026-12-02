package Sentry::Stacktrace::Origin;
use Mojo::Base -base, -signatures;

use Config     qw(%Config);
use List::Util qw(any first);
use Mojo::File ();
use Mojo::Home;

# Tells whether the code of a frame belongs to the application or to a
# library, and how to name its file.

# Detection touches the file system and is the same for every frame of the
# process
my ($Home, $Library_dirs);

has home           => sub { $Home //= _path(Mojo::Home->new->detect->to_abs) };
has library_dirs   => sub { $Library_dirs //= [_detect_library_dirs()] };
has in_app_include => sub { [] };
has in_app_exclude => sub { [] };

# Modules named by in_app_include/in_app_exclude override the location
sub is_in_app ($self, $module, $filename) {
  return 1 if _has_module_prefix($module, $self->in_app_include);
  return 0 if _has_module_prefix($module, $self->in_app_exclude);
  return 0 if defined $self->_library_dir_of($filename);

  # Relative names are either relative to an application lib directory or no
  # file at all (string eval, templates)
  return 1 if !Mojo::File->new($filename)->is_abs;

  return _is_below(_path($filename), $self->home);
}

# Library files are named like their module (Mojo/Exception.pm), application
# files relative to the home directory
sub filename ($self, $filename) {
  my $path        = Mojo::File->new($filename);
  my $library_dir = $self->_library_dir_of($filename);

  return $path->to_abs->to_rel($library_dir)->to_string if defined $library_dir;
  return $path->to_rel($self->home)->to_string
    if $path->is_abs && _is_below(_path($path), $self->home);
  return $filename;
}

sub _library_dir_of ($self, $filename) {
  my $path = _path(Mojo::File->new($filename)->to_abs);
  return first { _is_below($path, $_) } $self->library_dirs->@*;
}

# Perl's own and CPAN directories plus those of local::lib and Carton, which
# may live inside the application's home. Most specific first, so that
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

  my %unique = map { (_path(Mojo::File->new($_)->to_abs) => 1) } @config,
    @local;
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

sub _path ($file) {
  my $path = "$file";
  $path =~ s{(?<=.)/+\z}{};
  return $path;
}

1;
