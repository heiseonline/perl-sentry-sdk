use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::Rethrow ();

use Sentry::SDK;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Internal::ReportedExceptions;
use Sentry::Transport::Memory;
use Try::Tiny;
use Sentry::Internal::Process ();

my $Registry = 'Sentry::Internal::Stacktrace::Registry';
my $Reported = 'Sentry::Internal::ReportedExceptions';

# Evaluates a fixture of code as a string, for its error
sub eval_fixture($name) {
  my $file = "$FindBin::RealBin/lib/Fixture/Rethrow/$name";
  open my $fh, '<', $file or die "$file: $!";
  my $code = do {
    local $/;
    <$fh>;
  };
  eval $code; ## no critic (BuiltinFunctions::ProhibitStringyEval)
  return $@;
}

# The line of the throw the registry keeps for $exception
sub thrown_at($exception) {
  return $Registry->frames_for($exception)->[0][2];
}

describe 'A rethrow from a catch block' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
  };

  it 'keeps the throw of nested Try::Tiny blocks' => sub {
    eval { Fixture::Rethrow::try_tiny_rethrows() };
    is thrown_at($@), 13;
  };

  it 'keeps the throw when a function called by the catch block dies' => sub {
    eval { Fixture::Rethrow::try_tiny_rethrows_in_helper() };
    is thrown_at($@), 22;
  };

  it 'keeps the throw of nested Sentry::Internal::Try blocks' => sub {
    eval { Fixture::Rethrow::sentry_try_rethrows() };
    is thrown_at($@), 32;
  };

  it 'keeps the throw of nested Syntax::Keyword::Try blocks' => sub {
    eval {
      require Syntax::Keyword::Try;
      1;
    } or return pass('Syntax::Keyword::Try is not installed');
    is thrown_at(eval_fixture('keyword-try.code')), 5;
  };

  # Perl's own try/catch calls no subroutine, its blocks leave no trace in
  # the call stack: a die in the catch block has the same stack as the
  # original one
  it 'keeps the throw of nested try blocks of feature try' => sub {
    return pass('perl has no try/catch') if $] < 5.034;
    local our $TODO = 'not told apart from a new throw in the same frame';
    is thrown_at(eval_fixture('feature-try.code')), 6;
  };

  # E.g. a catch block reporting the exception before it passes it on
  it 'stays reported' => sub {
    eval {
      try {
        die "reported\n";
      } catch {
        $Reported->mark($_);
        die $_;
      };
    };
    ok $Reported->was_captured($@);
  };

  it 'is a new throw of a message a sibling function threw before' => sub {
    eval { Fixture::Rethrow::try_tiny_fails() };
    eval { Fixture::Rethrow::try_tiny_fails_in_catch() };
    is thrown_at($@), 45;
  };

  it 'is reported once, a throw in the next round of a loop again' => sub {
    my @reported;
    for (1 .. 2) {
      eval {
        try {
          die "again\n";
        } catch {
          die $_;
        };
      };
      push @reported, $Reported->was_captured($@);
      $Reported->mark($@);
    }
    is_deeply \@reported, [!!0, !!0];
  };

  it 'is a new throw of a message a catch block was not handed' => sub {
    Fixture::Rethrow::throws_message_not_handed();
    is_deeply [thrown_at("repeated\n"), $Reported->was_captured("repeated\n")],
      [56, !!0];
  };
};

runtests;
