use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(throw_frames);
use Local::Spec;

use Sentry::SDK;
use Sentry::Test;

# Moose's accessors are compiled from strings into a package named after
# how many were compiled before (Eval::Closure::Sandbox_N): what loads
# first changes the name. Their frames are placed at the declaration.

my $lib = "$FindBin::RealBin/lib/Local/GeneratedCode";

# The two innermost frames of the error $code throws
sub innermost_frames ($code) {
  my $sentry = Sentry::Test->start({
    dsn                     => 'https://key@example.com/1',
    project_root            => $lib,
    in_app_exclude          => ['main'],
    traces_sample_rate      => 0,
    include_local_variables => 0,
  });
  eval { $code->(); 1 } or Sentry::SDK->capture_exception($@);
  Sentry::Test->stop;
  my @frames = throw_frames($sentry->events->[0])->@*;
  return [@frames[-2, -1]];
}

sub has_moose () {
  return eval { require Moose; require Local::GeneratedCode::Shape; 1 };
}

describe 'Frames of Moose accessors' => sub {
  it 'are placed at the attribute declaration' => sub {
    return pass 'Moose is not installed' if !has_moose();
    my $frames
      = innermost_frames(sub { Local::GeneratedCode::Shape->new->area });

    is_deeply $frames,
      [
        {
          filename     => 'Shape.pm',
          abs_path     => "$lib/Shape.pm",
          lineno       => 7,
          module       => 'Local::GeneratedCode::Shape',
          function     => 'Local::GeneratedCode::Shape::area',
          in_app       => 1,
          context_line =>
          q{has area => (is => 'ro', lazy => 1, builder => '_build_area');},
          pre_context => [
            'use Moose;',
            '',
            '# Application code for t/stacktrace-generated-code.t, the project root of',
            '# its tests. Its lines are part of the expectations.',
            '',
          ],
          post_context => [
            '', 'sub _build_area { die "no area\n" }',
            '', '__PACKAGE__->meta->make_immutable;',
            '',
          ],
        },
        {
          filename     => 'Shape.pm',
          abs_path     => "$lib/Shape.pm",
          lineno       => 9,
          module       => 'Local::GeneratedCode::Shape',
          function     => 'Local::GeneratedCode::Shape::_build_area',
          in_app       => 1,
          context_line => 'sub _build_area { die "no area\n" }',
          pre_context  => [
            '# Application code for t/stacktrace-generated-code.t, the project root of',
            '# its tests. Its lines are part of the expectations.',
            '',
            q{has area => (is => 'ro', lazy => 1, builder => '_build_area');},
            '',
          ],
          post_context => ['', '__PACKAGE__->meta->make_immutable;', '', '1;',],
        },
      ];
  };

  # Moose numbers its anonymous classes, e.g. of roles applied to objects,
  # in the order they are made
  it 'name anonymous classes without their number' => sub {
    return pass 'Moose is not installed' if !has_moose();
    my $frames = innermost_frames(sub {
      my $shape = Local::GeneratedCode::Shape->new;
      Moose::Util::apply_all_roles($shape, 'Local::GeneratedCode::Labelled');
      $shape->label;
    });

    is_deeply $frames,
      [
        {
          filename     => 'Labelled.pm',
          abs_path     => "$lib/Labelled.pm",
          lineno       => 7,
          module       => 'Moose::Meta::Class::__ANON__::SERIAL',
          function     => 'Moose::Meta::Class::__ANON__::SERIAL::label',
          in_app       => 1,
          context_line =>
          q{has label => (is => 'ro', lazy => 1, builder => '_build_label');},
          pre_context => [
            'use Moose::Role;',
            '',
            '# A role applied to objects of t/stacktrace-generated-code.t: Moose makes',
            '# an anonymous class for them. Its lines are part of the expectations.',
            '',
          ],
          post_context =>
          ['', 'sub _build_label { die "no label\n" }', '', '1;'],
        },
        {
          filename     => 'Labelled.pm',
          abs_path     => "$lib/Labelled.pm",
          lineno       => 9,
          module       => 'Local::GeneratedCode::Labelled',
          function     => 'Local::GeneratedCode::Labelled::_build_label',
          in_app       => 1,
          context_line => 'sub _build_label { die "no label\n" }',
          pre_context  => [
            '# A role applied to objects of t/stacktrace-generated-code.t: Moose makes',
            '# an anonymous class for them. Its lines are part of the expectations.',
            '',
            q{has label => (is => 'ro', lazy => 1, builder => '_build_label');},
            '',
          ],
          post_context => ['', '1;'],
        },
      ];
  };
};

runtests;
