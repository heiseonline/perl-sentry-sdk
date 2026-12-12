use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::SourceFileRegistry::ContextLine;

my $Source_code = q{line1
line2
line3
line4
line5
line6
line7
line8
line9
};

describe 'Sentry::Internal::SourceFileRegistry::ContextLine' => sub {
  my $context;

  before each => sub {
    $context = Sentry::Internal::SourceFileRegistry::ContextLine->new(
      content    => $Source_code,
      line_count => 2
    );
  };

  it 'takes up to line_count lines before the line' => sub {
    is_deeply [map { $context->get($_)->{pre_context} } -1, 0 .. 4, 666],
      [[], [], [], [qw(line1)], [qw(line1 line2)], [qw(line2 line3)], []];
  };

  it 'takes up to line_count lines after the line' => sub {
    is_deeply [map { $context->get($_)->{post_context} } -1, 1, 7, 8, 666],
      [[], [qw(line2 line3)], [qw(line8 line9)], [qw(line9)], []];
  };

  # Lines count from 1: a frame of line 0 or below (e.g. of an eval
  # perl knows no line of) must not show lines from the end of the file
  it 'has no line below 1' => sub {
    is_deeply [map { $context->get($_) } 0, -1],
      [({ pre_context => [], context_line => undef, post_context => [] }) x 2];
  };

  it 'get' => sub {
    is_deeply(
      $context->get(5),
      {
        pre_context  => [qw(line3 line4)],
        context_line => 'line5',
        post_context => [qw(line6 line7)],
      }
    );
  };

  # A line past the end (a stale frame, a file that does not exist) must not
  # make lines up for later frames of the same file
  it 'leaves lines past the end alone' => sub {
    $context->get(12);

    is_deeply [$context->get(8), $context->get(1)],
      [
        {
          pre_context  => [qw(line6 line7)],
          context_line => 'line8',
          post_context => [qw(line9)],
        },
        {
          pre_context  => [],
          context_line => 'line1',
          post_context => [qw(line2 line3)],
        }
      ];
  };
};

runtests;
