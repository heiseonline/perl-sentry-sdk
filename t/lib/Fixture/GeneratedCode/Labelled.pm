package Fixture::GeneratedCode::Labelled;
use Moose::Role;

# Fixture of t/stacktrace-generated-code.t: a role applied to objects,
# Moose makes an anonymous class for them. Asserted literally.

has label => (is => 'ro', lazy => 1, builder => '_build_label');

sub _build_label { die "no label\n" }

1;
