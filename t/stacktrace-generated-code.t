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

describe 'Frames of Moose accessors' => sub {
  it 'are placed at the attribute declaration' => sub {
    return pass 'Moose is not installed' if !eval { require Moose; 1 };
    require Local::GeneratedCode::Shape;
    my $sentry = Sentry::Test->start({
      dsn                     => 'https://key@example.com/1',
      project_root            => $lib,
      in_app_exclude          => ['main'],
      traces_sample_rate      => 0,
      include_local_variables => 0,
    });

    eval { Local::GeneratedCode::Shape->new->area; 1 }
      or Sentry::SDK->capture_exception($@);
    Sentry::Test->stop;

    my @frames = throw_frames($sentry->events->[0])->@*;
    is_deeply [@frames[-2, -1]],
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
};

runtests;
