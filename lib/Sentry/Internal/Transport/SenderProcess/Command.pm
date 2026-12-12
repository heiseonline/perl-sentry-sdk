package Sentry::Internal::Transport::SenderProcess::Command;
use Sentry::Internal::Base;

use Config                    qw(%Config);
use File::Basename            qw(basename);
use File::Spec                ();
use List::Util                qw(first);
use Sentry::Internal::Runtime ();

# How a worker starts its sender process (see
# Sentry::Internal::Transport::SenderProcess): the perl, its arguments and
# its environment

use constant _SAFE_PATH => '/usr/bin:/bin';

# Absolute, for taint mode and the worker's changing directory. mod_perl's
# $^X is the web server. perlpath, where perl was configured to be
# installed, is no more than a fallback: a relocated perl lacks it.
sub perl ($class) {
  for my $perl (_running_perl(), $Config{perlpath}) {
    next if !defined $perl || basename($perl) !~ /perl/i;
    my ($path) = $perl =~ m{\A(/[^\0]+)\z} or next;
    return $path if -x $path;
  }
  return undef;
}

# $perl with the worker's @INC and taint mode, which perl only takes from
# its command line. Relative directories are meant as of the SDK's
# loading: the worker may have changed its directory since.
sub argv ($class, $perl) {
  my $directory = Sentry::Internal::Runtime->load_directory;
  return (
    $perl,
    (${^TAINT} ? (${^TAINT} > 0 ? '-T' : '-t') : ()),
    (map { '-I' . _untainted(_absolute($_, $directory)) } grep { !ref } @INC),
    '-MSentry::Internal::Transport::SenderProcess::Main',
    '-e',
    'Sentry::Internal::Transport::SenderProcess::Main->run(@ARGV)',
    $$,
  );
}

# Without what describes a request (CGI, FastCGI): its headers, HTTP_PROXY
# among them. The proxy is part of the configuration. Without PERL5OPT,
# whose modules (e.g. Sentry::SDK::Auto, setting up the whole SDK) are the
# worker's business. The rest is kept, e.g. what TLS libraries read. Under
# taint mode, what perl refuses to exec with: the sender looks up no
# program.
sub environment ($class) {
  my %environment = map { ($_ => $ENV{$_}) } grep {
    !/\A(?:HTTP_|CONTENT_|REQUEST_|REMOTE_|SERVER_|SCRIPT_|PATH_INFO|PATH_TRANSLATED|QUERY_STRING|GATEWAY_INTERFACE|AUTH_TYPE|DOCUMENT_|HTTPS|FCGI_|MOD_PERL)/
      && !/_proxy\z/i
      && $_ ne 'PERL5OPT'
  } keys %ENV;
  if (${^TAINT}) {
    delete @environment{qw(IFS CDPATH ENV BASH_ENV)};
    $environment{PATH} = _SAFE_PATH;
  }
  return %environment;
}

# Some systems leave $^X to argv[0]: relative to the directory the process
# started in (taken to be the SDK's), or a name the shell found in PATH.
# Under taint mode, PATH is the environment's, not to be trusted.
sub _running_perl () {
  return $^X if File::Spec->file_name_is_absolute($^X);
  return _absolute($^X, Sentry::Internal::Runtime->load_directory)
    if $^X =~ m{/};
  return undef if ${^TAINT};
  return
    first { -f && -x }
    map { File::Spec->catfile($_, $^X) }
    grep { File::Spec->file_name_is_absolute($_) } File::Spec->path;
}

# Relative to $directory; unknown (e.g. removed), as perl itself would
# read it
sub _absolute ($path, $directory) {
  return defined $directory ? File::Spec->rel2abs($path, $directory) : $path;
}

# Taint mode: what the command consists of is the worker's own perl and
# @INC, not input
sub _untainted ($value) {
  return $value =~ /\A(.*)\z/s ? $1 : $value;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Command - Internal: how the sender process is started

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess>.

=cut
