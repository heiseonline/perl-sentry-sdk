use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Test::More;
use Sentry::Try qw(try_catch try_wrapped);

{

  package My::FalseError;
  use overload bool => sub {0}, '""' => sub {'false error'}, fallback => 1;
}

subtest 'returns the result in the context of the caller' => sub {
  my @list   = try_catch(sub { wantarray ? (1, 2) : 'scalar' }, sub ($) { });
  my $scalar = try_catch(sub { wantarray ? (1, 2) : 'scalar' }, sub ($) { });
  my $void;
  try_catch(sub { $void = !defined wantarray }, sub ($) { });

  is_deeply [\@list, $scalar, $void], [[1, 2], 'scalar', 1];
};

subtest 'returns what the catch code returns for the error' => sub {
  my @caught = try_catch(sub { die "oops\n" }, sub ($error) { ($error, 2) });
  my $object
    = try_catch(sub { die bless {}, 'My::FalseError' }, sub ($error) {$error});

  is_deeply [\@caught, ref $object], [["oops\n", 2], 'My::FalseError'];
};

subtest 'leaves $@ of the caller alone' => sub {
  local $@ = 'before';
  try_catch(sub { die "inner\n" }, sub ($) { });
  try_catch(
    sub {
      eval {1}
    },
    sub ($) { }
  );

  is $@, 'before';
};

# What it runs may be the application's code: it sees what it would
# without the SDK
subtest 'shows the code and the catch code the $@ of the caller' => sub {
  local $@ = 'before';
  my @seen;
  try_catch(sub { push @seen, $@ }, sub ($) { });
  try_catch(sub { die "inner\n" },  sub ($) { push @seen, $@ });

  is_deeply \@seen, ['before', 'before'];
};

subtest 'try_wrapped runs code of the application as if called directly' =>
  sub {
    local $@ = 'before';
    my @seen;
    try_wrapped(
      sub {
        push @seen, $@;
        eval { die "inner\n" };
        1;
      },
      sub ($) { }
    );
    push @seen, $@;

    $@ = 'before';
    my $caught = try_wrapped(sub { die "oops\n" },
      sub ($error) { push @seen, $@; "caught $error" });
    push @seen, $@, $caught;

    is_deeply \@seen,
    ['before', "inner\n", 'before', 'before', "caught oops\n"];
  };

subtest 'lets the catch code rethrow' => sub {
  ok !eval {
    try_catch(sub { die "first\n" }, sub ($error) { die "again: $error" });
    1;
  };
  is $@, "again: first\n";
};

done_testing;
