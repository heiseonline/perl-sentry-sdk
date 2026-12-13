use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Internal::Process ();
use Sentry::Internal::ReportedExceptions;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Scope;

# Mojolicious is optional
my $Has_mojolicious = eval {
  require Mojo::Exception;
  1;
};

my $Reported = 'Sentry::Internal::ReportedExceptions';
my $Registry = 'Sentry::Internal::Stacktrace::Registry';

# Frames of `main::run -> My::outer -> My::inner -> die`
my @Die = ('My', 'My.pm', 3, '__ANON__');
my @In_inner = ('My', 'My.pm', 8, 'My::inner');
my @Eval = ('My', 'My.pm', 8, '(eval)');
my @In_outer = ('main', 'app.pl', 20, 'My::outer');
my $Original = [[@Die], [@In_inner], [@Eval], [@In_outer]];
my $Rethrow = [['My', 'My.pm', 9, '__ANON__'], [@In_outer]];
my $Other = [[@Die], [@In_inner], ['main', 'app.pl', 30, 'My::other']];

sub error() {
  bless {}, 'My::Error';
}

describe 'Sentry::Internal::ReportedExceptions' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  describe 'was_captured()' => sub {
    my $exception;

    before each => sub {
      $exception = error();
      $Registry->record($_, $Original) for "boom\n", $exception;
      $Reported->mark($_) for "boom\n", $exception;
    };

    it 'stays true when the exception is rethrown' => sub {
      $Registry->record($_, $Rethrow) for "boom\n", $exception;

      is_deeply
        [
          map { $Reported->was_captured($_) }
            "boom\n",
            $exception,
            error(),
            "other\n",
        ],
        [!!1, !!1, !!0, !!0];
    };

    it 'holds for one captured before it is thrown' => sub {
      my $unthrown = error();
      $Reported->mark($_) for "unthrown\n", $unthrown;
      $Registry->record($_, $Original) for "unthrown\n", $unthrown;

      is_deeply
        [
          map { [$Reported->was_captured($_), $Registry->frames_for($_)] }
            "unthrown\n",
            $unthrown,
        ],
        [[!!1, $Original], [!!1, $Original]];
    };

    it 'is false for a new throw elsewhere' => sub {
      $Registry->record($_, $Other) for "boom\n", $exception;

      is_deeply [map { $Reported->was_captured($_) } "boom\n", $exception],
        [!!0, !!0];
    };

    it 'holds for what the captured wrapper was made of' => sub {
      my $wrapped = error();
      $Registry->record("failed: boom\n", $Original);
      $Registry->record_wrapping("failed: boom\n", $wrapped);
      $Registry->record($wrapped, $Original);
      $Reported->mark("failed: boom\n");

      is_deeply
        [
          map { $Reported->was_captured($_) }
            "failed: boom\n",
            $wrapped,
            error(),
        ],
        [!!1, !!1, !!0];
    };

    # E.g. an object kept in a constant, captured once per request
    it 'holds in the unit given, if one is' => sub {
      my $captured = error();
      my ($unit, $other) = ([], []);
      $Reported->mark($captured, $unit);

      is_deeply
        [map { $Reported->was_captured($captured, $_) } undef, $unit, $other],
        [!!1, !!1, !!0];
    };
  };

  describe 'is_reported()' => sub {
    it 'tells objects by identity' => sub {
      my $captured = error();
      $Reported->mark($captured);

      is_deeply [map { $Reported->is_reported($_) } $captured, error()],
        [!!1, !!0];
    };

    # The die handler records every throw: a new one starts unreported
    it 'counts a string for its recorded throw only' => sub {
      $Reported->mark("unseen\n");
      $Registry->record("seen\n", [['main', 'x', 1, 'f']]);
      $Reported->mark("seen\n");
      my @before = map { $Reported->is_reported($_) } "unseen\n", "seen\n";
      $Registry->record("seen\n", [['main', 'y', 2, 'g']]);

      is_deeply [@before, $Reported->is_reported("seen\n")], [!!0, !!1, !!0];
    };

    it 'counts the string a Mojo::Exception wraps' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      $Registry->record("wrapped\n", [['main', 'x', 1, 'f']]);
      $Reported->mark("wrapped\n");
      my $wrapper = Mojo::Exception->new("wrapped\n");
      $Registry->record_wrapping($wrapper, "wrapped\n");

      is_deeply
        [
          $Reported->is_reported($wrapper),
          $Reported->is_reported(Mojo::Exception->new),
        ],
        [!!1, !!0];
    };

    it 'holds in the isolation scope the client captured it in' => sub {
      my $captured = error();
      my $client = Sentry::Client->new(
        transport => Mock::Sentry::Transport::HTTP->new,
      );
      my $scope;
      Sentry::Scope->with_isolation_scope(sub ($isolation) {
        $scope = $isolation;
        $client->capture_exception($captured);
      });

      is_deeply
        [
          map { $Reported->is_reported($captured, $_) }
            $scope,
            Sentry::Scope->get_isolation_scope,
        ],
        [!!1, !!0];
    };
  };
};

runtests;
