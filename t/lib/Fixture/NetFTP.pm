package Fixture::NetFTP;
use Sentry::Internal::Base;

# Fixture of t/integration-net-ftp.t: the test asserts its lines literally;
# change both together.

# A call with arguments Net::FTP croaks on, at the caller
sub change_directory_wrongly ($ftp) {
  return $ftp->cwd(1, 2);
}

1;
