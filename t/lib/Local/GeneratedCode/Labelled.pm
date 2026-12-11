package Local::GeneratedCode::Labelled;
use Moose::Role;

# A role applied to objects of t/stacktrace-generated-code.t: Moose makes
# an anonymous class for them. Its lines are part of the expectations.

has label => (is => 'ro', lazy => 1, builder => '_build_label');

sub _build_label { die "no label\n" }

1;
