use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::SDK;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Transport::Memory;
use Sentry::Internal::Try qw(try_catch);
use Try::Tiny;
use Sentry::Internal::Process ();

my $Registry = 'Sentry::Internal::Stacktrace::Registry';

# The lines of the dies, by name
my %Line;

# The line of the throw the registry keeps for $exception
sub thrown_at ($exception) {
  return $Registry->frames_for($exception)->[0][2];
}

sub try_tiny_rethrows {
  try {
    try { $Line{try_tiny} = __LINE__; die "nested\n" }
    catch { die $_ };
  } catch {
    die $_
  };
  return;
}

sub try_tiny_rethrows_in_helper {
  try { $Line{helper} = __LINE__; die "helped\n" }
  catch { rethrow($_) };
  return;
}

sub rethrow ($exception) { die $exception }

sub sentry_try_rethrows {
  try_catch(
    sub {
      try_catch(sub { $Line{sentry_try} = __LINE__; die "nested\n" },
        sub ($error) { die $error });
    },
    sub ($error) { die $error }
  );
  return;
}

sub try_tiny_fails {
  try { $Line{fails} = __LINE__; die "failed\n" } catch { }
}

sub try_tiny_fails_in_catch {
  try { die "other\n" } catch { $Line{in_catch} = __LINE__; die "failed\n" };
  return;
}

describe 'A rethrow from a catch block' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
  };

  it 'keeps the throw of nested Try::Tiny blocks' => sub {
    eval { try_tiny_rethrows() };
    is thrown_at($@), $Line{try_tiny};
  };

  it 'keeps the throw when a function called by the catch block dies' => sub {
    eval { try_tiny_rethrows_in_helper() };
    is thrown_at($@), $Line{helper};
  };

  it 'keeps the throw of nested Sentry::Internal::Try blocks' => sub {
    eval { sentry_try_rethrows() };
    is thrown_at($@), $Line{sentry_try};
  };

  it 'keeps the throw of nested Syntax::Keyword::Try blocks' => sub {
    eval { require Syntax::Keyword::Try; 1 }
      or return pass('Syntax::Keyword::Try is not installed');
    eval <<~'PERL';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      use Syntax::Keyword::Try;
      try {
        try { $Line{keyword} = __LINE__; die "nested\n" }
        catch ($e) { die $e }
      }
      catch ($e) { die $e }
      PERL
    is thrown_at($@), $Line{keyword};
  };

  # Perl's own try/catch calls no subroutine, its blocks leave no trace in
  # the call stack: a die in the catch block has the same stack as the
  # original one
  it 'keeps the throw of nested try blocks of feature try' => sub {
    return pass('perl has no try/catch') if $] < 5.034;
    local our $TODO = 'not told apart from a new throw in the same frame';
    eval <<~'PERL';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      use feature 'try';
      no warnings 'experimental::try';
      try {
        try { $Line{feature} = __LINE__; die "nested\n" }
        catch ($e) { die $e }
      }
      catch ($e) { die $e }
      PERL
    is thrown_at($@), $Line{feature};
  };

  # E.g. a catch block reporting the exception before it passes it on
  it 'stays reported' => sub {
    eval {
      try { die "reported\n" }
      catch { $Registry->mark_reported($_); die $_ };
    };
    ok $Registry->is_reported($@);
  };

  it 'is a new throw of a message a sibling function threw before' => sub {
    eval { try_tiny_fails() };
    eval { try_tiny_fails_in_catch() };
    is thrown_at($@), $Line{in_catch};
  };

  it 'is reported once, a throw in the next round of a loop again' => sub {
    my @reported;
    for (1 .. 2) {
      eval {
        try { die "again\n" } catch { die $_ };
      };
      push @reported, $Registry->is_reported($@);
      $Registry->mark_reported($@);
    }
    is_deeply \@reported, [!!0, !!0];
  };

  # The try call has the same place in every round
  it 'is a new throw of a message a catch block was not handed' => sub {
    my $repeated;
    for my $round (1 .. 2) {
      eval {
        try { die $round == 1 ? "repeated\n" : "first\n" }
        catch {
          $Registry->mark_reported($_);
          if ($round == 2) { $repeated = __LINE__; die "repeated\n" }
        };
      };
    }
    is_deeply [thrown_at("repeated\n"), $Registry->is_reported("repeated\n")],
      [$repeated, !!0];
  };
};

runtests;
