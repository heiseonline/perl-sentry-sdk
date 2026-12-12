package Fixture::MojoTemplate;
use Sentry::Internal::Base;

# Fixture of t/integration-mojo-template.t: the test asserts its lines
# literally; change both together.

# A helper called by a template
sub fails_in_helper { die "boom\n" }

1;
