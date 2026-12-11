package Local::GeneratedCode::Shape;
use Moose;

# Application code for t/stacktrace-generated-code.t, the project root of
# its tests. Its lines are part of the expectations.

has area => (is => 'ro', lazy => 1, builder => '_build_area');

sub _build_area { die "no area\n" }

__PACKAGE__->meta->make_immutable;

1;
