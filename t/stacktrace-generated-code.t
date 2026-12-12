use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(throw_frames);
use Local::Match qw(integer is_matching string_matching);
use Local::Spec;

use Sentry::SDK;
use Sentry::Test;

# Moose's accessors are compiled from strings into a package named after
# how many were compiled before (Eval::Closure::Sandbox_N): what loads
# first changes the name. Their frames are placed at the declaration.

my $lib = "$FindBin::RealBin/lib/Fixture/GeneratedCode";

# The two innermost frames of the error $code throws
sub innermost_frames ($code, %options) {
  my $sentry = Sentry::Test->start({
    dsn                     => 'https://key@example.com/1',
    project_root            => $lib,
    in_app_exclude          => ['main'],
    traces_sample_rate      => 0,
    include_local_variables => 0,
    %options,
  });
  eval { $code->(); 1 } or Sentry::SDK->capture_exception($@);
  Sentry::Test->stop;
  my @frames = throw_frames($sentry->events->[0])->@*;
  return [@frames[-2, -1]];
}

sub has_moose () {
  return eval { require Moose; require Fixture::GeneratedCode::Shape; 1 };
}

describe 'Frames of Moose accessors' => sub {
  it 'are placed at the attribute declaration' => sub {
    return pass 'Moose is not installed' if !has_moose();
    my $frames
      = innermost_frames(sub { Fixture::GeneratedCode::Shape->new->area });

    is_deeply $frames,
      [
        {
          filename     => 'Shape.pm',
          abs_path     => "$lib/Shape.pm",
          lineno       => 7,
          module       => 'Fixture::GeneratedCode::Shape',
          function     => 'Fixture::GeneratedCode::Shape::area',
          in_app       => 1,
          context_line =>
          q{has area => (is => 'ro', lazy => 1, builder => '_build_area');},
          pre_context => [
            'use Moose;',
            '',
            '# Fixture of t/stacktrace-generated-code.t: application code, the project',
            '# root of its tests. Asserted literally; change both together.',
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
          module       => 'Fixture::GeneratedCode::Shape',
          function     => 'Fixture::GeneratedCode::Shape::_build_area',
          in_app       => 1,
          context_line => 'sub _build_area { die "no area\n" }',
          pre_context  => [
            '# Fixture of t/stacktrace-generated-code.t: application code, the project',
            '# root of its tests. Asserted literally; change both together.',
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
      my $shape = Fixture::GeneratedCode::Shape->new;
      Moose::Util::apply_all_roles($shape,
        'Fixture::GeneratedCode::Labelled');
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
            '# Fixture of t/stacktrace-generated-code.t: a role applied to objects,',
            '# Moose makes an anonymous class for them. Asserted literally.',
            '',
          ],
          post_context =>
          ['', 'sub _build_label { die "no label\n" }', '', '1;'],
        },
        {
          filename     => 'Labelled.pm',
          abs_path     => "$lib/Labelled.pm",
          lineno       => 9,
          module       => 'Fixture::GeneratedCode::Labelled',
          function     => 'Fixture::GeneratedCode::Labelled::_build_label',
          in_app       => 1,
          context_line => 'sub _build_label { die "no label\n" }',
          pre_context  => [
            '# Fixture of t/stacktrace-generated-code.t: a role applied to objects,',
            '# Moose makes an anonymous class for them. Asserted literally.',
            '',
            q{has label => (is => 'ro', lazy => 1, builder => '_build_label');},
            '',
          ],
          post_context => ['', '1;'],
        },
      ];
  };
};

describe 'Frames of Moo accessors' => sub {
  it 'are code of the class they were generated for' => sub {
    return pass 'Moo is not installed'
      if !eval { require Moo; require Fixture::GeneratedCode::Cursor; 1 };
    my $frames = innermost_frames(
      sub { Fixture::GeneratedCode::Cursor->new->result },
      in_app_exclude => ['main', 'Fixture::GeneratedCode::Cursor']
    );

    # Perl's counter of string evals depends on what ran before
    is_matching $frames,
      [
        {
          filename => '(eval)',
          abs_path => string_matching(qr/\A\(eval [0-9]+\)\z/),
          lineno   => integer(),
          module   => 'Method::Generate::Accessor::_Generated',
          function => 'Fixture::GeneratedCode::Cursor::result',
          in_app   => 0,
        },
        {
          filename     => 'Cursor.pm',
          abs_path     => "$lib/Cursor.pm",
          lineno       => 8,
          module       => 'Fixture::GeneratedCode::Cursor',
          function     => 'Fixture::GeneratedCode::Cursor::_build_result',
          in_app       => 0,
          context_line => 'sub _build_result { die "no result\n" }',
          pre_context  => [
            '',
            '# Fixture of t/stacktrace-generated-code.t: library code, by in_app_exclude',
            '',
            q{has result => (is => 'lazy');},
            '',
          ],
          post_context => ['', '1;'],
        },
      ];
  };
};

runtests;
