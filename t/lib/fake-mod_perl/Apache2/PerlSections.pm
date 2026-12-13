package Apache2::PerlSections;
use Sentry::Internal::Base;

# Set while a <Perl> section is evaluated
our $Server;

sub server($class) {
  return $Server;
}

1;
