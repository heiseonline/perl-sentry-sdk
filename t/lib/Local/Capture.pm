package Local::Capture;
use Sentry::Internal::Base;

use Exporter 'import';
use File::Temp ();
use IO::Handle ();

our @EXPORT_OK = qw(capture debug_log_of stdout_of stderr_of);

# What code writes to STDOUT and STDERR, by file descriptor: also what
# programs it starts write, and XS code. Test::More writes to copies of
# both made when it was loaded, so the TAP goes on as before.

# ($stdout, $stderr, what the code returned)
sub capture :prototype(&) ($code) {
  return _capture($code, \*STDOUT, \*STDERR);
}

sub stdout_of :prototype(&) ($code) {
  return (_capture($code, \*STDOUT))[0];
}

sub stderr_of :prototype(&) ($code) {
  return (_capture($code, \*STDERR))[0];
}

# What the SDK logs while code runs with debug on
sub debug_log_of :prototype(&) ($code) {
  require Sentry::Internal::Logger;
  my $logger = Sentry::Internal::Logger::logger();
  my $active = $logger->active_contexts;
  $logger->set_debug(1);
  my ($log) = eval { _capture($code, \*STDERR) };
  my $error = $@;
  $logger->active_contexts($active);
  die $error if $error;
  return $log;
}

# The output to each handle, followed by what the code returned; the
# handles are restored, also if the code dies. $@ stays as the code left
# it, e.g. for eval { ... } within.
sub _capture($code, @handles) {
  my @captures;
  for my $handle (@handles) {
    # Those redirected already go back if the next one cannot
    push @captures,
      eval { _redirect($handle) } //
        do {
          my $error = $@;
          _restore($_) for @captures;
          die $error;
        };
  }
  my (@result, $left);
  my $ok = eval {
    @result = $code->();
    $left = $@;
    1;
  };
  my $error = $@;
  my @output = map { _restore($_) } @captures;
  die $error if !$ok;
  $@ = $left; ## no critic (Variables::RequireLocalizedPunctuationVars)
  return (@output, @result);
}

# Captured with the handle's layers (e.g. :encoding(UTF-8)), so that the
# test reads what the code wrote
sub _redirect($handle) {
  $handle->flush;
  my $layers = join '',
    map { ":$_" }
      grep { !/\A(?:unix|perlio|stdio|crlf)\z/ }
      PerlIO::get_layers($handle);
  open my $saved, '>&', $handle or die "Cannot dup: $!";
  my $file = File::Temp->new;
  open $handle, ">&$layers", $file or die "Cannot redirect: $!";
  return {
    handle => $handle,
    saved => $saved,
    file => $file,
    layers => $layers,
    autoflush => $handle->autoflush(1),
  };
}

sub _restore($capture) {
  my ($handle, $file, $layers) = $capture->@{qw(handle file layers)};
  $handle->flush;
  open $handle, ">&$layers", $capture->{saved} or die "Cannot restore: $!";
  $handle->autoflush($capture->{autoflush});
  close $capture->{saved};
  open my $in, "<:raw$layers", $file->filename or die "Cannot read: $!";
  local $/;
  return scalar(<$in>) // '';
}

1;
