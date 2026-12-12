package Fixture::HTMLTemplate;
use Sentry::Internal::Base;

# Fixture of t/integration-html-template.t: the test asserts its lines literally; change both
# together.

# Application code giving output an odd number of parameters
sub output_odd ($template) {
  return $template->output('odd');
}

1;
