package Local::Fork;
use Sentry::Internal::Base;

use Exporter qw(import);
use POSIX ();
use Storable qw(nfreeze thaw);

our @EXPORT_OK = qw(in_child);

# Runs $code in a forked child and returns what it returned (plain data). The child leaves by POSIX::_exit: neither END blocks nor
# the destructors of the parent's objects run in it.
sub in_child($code) {
  pipe my $reader, my $writer or die "pipe: $!";
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $reader;
    my $result = eval { [$code->()] } // [{ died => "$@" }];
    binmode $writer;
    print {$writer} nfreeze($result);
    close $writer;
    POSIX::_exit(0);
  }
  close $writer;
  binmode $reader;
  my $frozen = do {
    local $/;
    readline $reader;
  };
  close $reader;
  waitpid $pid, 0;
  my $result = thaw($frozen);
  return wantarray ? $result->@* : $result->[0];
}

1;
