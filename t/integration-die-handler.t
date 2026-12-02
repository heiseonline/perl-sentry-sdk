# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Carp qw(croak);
use Mock::Sentry::Transport::HTTP;
use Mojo::JSON   qw(decode_json encode_json);
use Scalar::Util qw(refaddr);
use Sentry::Client;
use Sentry::Integration::DieHandler;
use Sentry::Stacktrace::Registry;
use Try::Tiny;

my ($DIE_LINE, $NEWLINE_DIE_LINE, $CALL_LINE, $CAPTURE_LINE);

sub throws_string       { $DIE_LINE         = __LINE__; die 'boom' }
sub throws_newline      { $NEWLINE_DIE_LINE = __LINE__; die "boom\n" }
sub calls_throws_string { $CALL_LINE        = __LINE__; throws_string() }

sub captured_frames ($exception) {
  my $transport = Mock::Sentry::Transport::HTTP->new;
  $CAPTURE_LINE = __LINE__ + 1;
  Sentry::Client->new(_transport => $transport)->capture_exception($exception);
  my $stacktrace
    = $transport->events_sent->[0]{exception}{values}[0]{stacktrace};
  return decode_json(encode_json($stacktrace))->{frames};
}

sub install_handler ($previous = undef) {
  $SIG{__DIE__} = $previous;
  Sentry::Stacktrace::Registry->clear;
  Sentry::Integration::DieHandler->new->setup_once(sub { });
}

describe 'Sentry::Integration::DieHandler' => sub {
  after each => sub {
    $SIG{__DIE__} = undef;
  };

  describe 'leaves exceptions untouched' => sub {
    before each => sub { install_handler() };

    it 'string without newline' => sub {
      eval { throws_string() };
      is_deeply [ref $@, $@],
        ['', "boom at ${\ __FILE__ } line $DIE_LINE.\n"];
    };

    it 'string with newline' => sub {
      eval { die "boom\n" };
      is_deeply [ref $@, $@], ['', "boom\n"];
    };

    it 'objects' => sub {
      my $exception = bless {}, 'My::Exception';
      eval { die $exception };
      is refaddr($@), refaddr($exception);
    };

    it 'unblessed references' => sub {
      my $exception = { code => 42 };
      eval { die $exception };
      is refaddr($@), refaddr($exception);
    };

    it 'failing require' => sub {
      eval { require Does::Not::Exist };
      is_deeply [ref $@, $@ =~ /^Can't locate Does\/Not\/Exist\.pm/ ? 1 : 0],
        ['', 1];
    };

    it 'croak' => sub {
      eval { croak 'carped' };
      is_deeply [ref $@, $@ =~ /^carped at / ? 1 : 0], ['', 1];
    };

    it 'die inside a string eval' => sub {
      eval 'die "string eval\n"';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      is $@, "string eval\n";
    };
  };

  describe 'chaining' => sub {
    it 'calls the handler installed before' => sub {
      my @seen;
      install_handler(sub { push @seen, @_ });

      eval { die "boom\n" };
      is_deeply [\@seen, $@], [["boom\n"], "boom\n"];
    };

    it 'lets the previous handler replace the exception' => sub {
      install_handler(sub { die { wrapped => shift } });

      eval { die "boom\n" };
      is_deeply $@, { wrapped => "boom\n" };
    };

    it 'calls a handler given by name' => sub {
      our @named_seen = ();
      no warnings 'once';
      *main::named_handler = sub { push @named_seen, @_ };
      install_handler('main::named_handler');

      eval { die "boom\n" };
      is_deeply \@named_seen, ["boom\n"];
    };

    it 'ignores DEFAULT and IGNORE' => sub {
      install_handler('DEFAULT');
      eval { die "boom\n" };
      is $@, "boom\n";
    };
  };

  describe 'stack traces' => sub {
    before each => sub { install_handler() };

    it 'reports where a string exception was thrown' => sub {
      eval { calls_throws_string() };
      my @frames = captured_frames($@)->@*;

      is_deeply [map { [$_->@{qw(abs_path lineno function)}] }
          @frames[-2, -1]],
        [
          [__FILE__, $CALL_LINE, 'main::calls_throws_string'],
          [__FILE__, $DIE_LINE,  'main::throws_string'],
        ];
    };

    it 'contains no frames of the SDK' => sub {
      eval { throws_string() };
      is_deeply [
        grep { "$_->{module} @{[ $_->{function} // '' ]}" =~ /Sentry::/ }
          captured_frames($@)->@*
      ], [];
    };

    it 'keeps the original location on rethrow' => sub {
      eval {
        eval { throws_string() };
        die $@;
      };
      my $innermost = captured_frames($@)->[-1];

      is $innermost->{lineno}, $DIE_LINE;
    };

    it
      'keeps the original location on rethrow from a Try::Tiny catch block' =>
      sub {
        eval {
          try { throws_newline() } catch { die $_ };
        };
        my $innermost = captured_frames($@)->[-1];

        is $innermost->{lineno}, $NEWLINE_DIE_LINE;
      };

    it 'reports the latest of two places throwing the same message' => sub {
      eval { throws_newline() };
      eval { die "boom\n" };
      my $other_line = __LINE__ - 1;
      my $innermost  = captured_frames($@)->[-1];

      is $innermost->{lineno}, $other_line;
    };

    it 'falls back to the capture location without a recorded stack' => sub {
      Sentry::Stacktrace::Registry->clear;
      my $innermost = captured_frames("unknown\n")->[-1];

      is_deeply [$innermost->@{qw(abs_path lineno function)}],
        [__FILE__, $CAPTURE_LINE, 'main::captured_frames'];
    };
  };
};

runtests;
