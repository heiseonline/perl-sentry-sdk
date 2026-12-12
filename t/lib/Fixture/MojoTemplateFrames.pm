package Fixture::MojoTemplateFrames;
use Sentry::Internal::Base;

# Fixture of t/integration-mojo-template-frames.t: the test asserts its
# lines literally; change both together.

# Helpers that call the shop, anonymous as applications add them
sub add_helpers ($app) {
  $app->helper(
    fail_with_object => sub ($c) {
      Fixture::MojoTemplateFrames::Shop::fail_with_object();
    }
  );
  $app->helper(
    fail_with_string => sub ($c) {
      Fixture::MojoTemplateFrames::Shop::fail_with_string();
    }
  );
  return;
}

package Fixture::MojoTemplateFrames::Error {
  sub new ($class) { bless {}, $class }
}

package Fixture::MojoTemplateFrames::Shop {
  sub fail_with_object { die Fixture::MojoTemplateFrames::Error->new }
  sub fail_with_string { die "no stock\n" }
}

1;
