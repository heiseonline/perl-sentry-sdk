use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Clock;
use Sentry::Uwe;

# Noon UTC: the first of April in every time zone
use constant APRIL_FIRST  => 1_806_580_800;          # 2027-04-01T12:00:00Z
use constant APRIL_SECOND => APRIL_FIRST + 86_400;

sub crumbs_of ($epoch, %options) {
  my $again = delete $options{again};
  my $clock = Sentry::Test::Clock->freeze($epoch);
  my $sentry;
  capture_stderr {
    $sentry = Sentry::Test->run(
      \%options,
      sub ($sentry) {
        Sentry::SDK->init(Sentry::Options->last_given) if $again;
        Sentry::SDK->capture_message('Wer ist dabei?');
      }
    );
  };
  return [map { $_->{message} } ($sentry->last_event->{breadcrumbs} // [])->@*];
}

describe 'Sentry::Uwe' => sub {
  it 'is dabei on the first of April, with debug on' => sub {
    is_deeply crumbs_of(APRIL_FIRST, debug => 1), [Sentry::Uwe::MESSAGE];
  };

  it 'is dabei once, also if init runs again' => sub {
    is_deeply crumbs_of(APRIL_FIRST, debug => 1, again => 1),
      [Sentry::Uwe::MESSAGE];
  };

  it 'stays away without debug and on other days' => sub {
    is_deeply [crumbs_of(APRIL_FIRST), crumbs_of(APRIL_SECOND, debug => 1)],
      [[], []];
  };
};

runtests;
