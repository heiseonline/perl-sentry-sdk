package Net::FTP;
use strict;

# A Net::FTP lacking what Sentry::Integration::NetFTP patches, as a version
# it does not know might
our $VERSION = '0.01';
sub new {
  return bless {}, shift;
}
sub hello {
  return 'hello';
}
1;
