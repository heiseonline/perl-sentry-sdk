package Fixture::GeneratedCode::Shape;
use Moose;

# Fixture of t/stacktrace-generated-code.t: application code, the project
# root of its tests. Asserted literally; change both together.

has area => (is => 'ro', lazy => 1, builder => '_build_area');

sub _build_area { die "no area\n" }

__PACKAGE__->meta->make_immutable;

1;
