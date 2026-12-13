use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(encode_json);
use Sentry::Test::Clock;
use Sentry::Internal::DataCategory;
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND SAMPLE_RATE);

use constant EPOCH => 1_767_225_600;

describe 'Sentry::Internal::Transport::ClientReports' => sub {
  my $clock;

  before each => sub { $clock = Sentry::Test::Clock->freeze(EPOCH) };
  after each => sub { $clock->unfreeze };

  it 'takes the discards as one report item and forgets them' => sub {
    my $reports = Sentry::Internal::Transport::ClientReports->new;
    $reports->record(
      SAMPLE_RATE,
      Sentry::Internal::DataCategory::SPAN,
      3,
    )->record(BEFORE_SEND, Sentry::Internal::DataCategory::ERROR);

    is_deeply [$reports->take_item->payload, $reports->is_empty],
      [
        {
          timestamp => EPOCH,
          discarded_events => [
            { reason => 'before_send', category => 'error', quantity => 1 },
            { reason => 'sample_rate', category => 'span', quantity => 3 },
          ],
        },
        !!1,
      ];
  };

  # client-reports.mdx, envelope-item: "Size limit: 4 KiB"
  it 'keeps a report item within 4 KiB, the rest for the next one' => sub {
    my $reports = Sentry::Internal::Transport::ClientReports->new;
    $reports->record(
      sprintf('reason_%03d', $_),
      Sentry::Internal::DataCategory::ERROR,
      $_,
    ) for 1 .. 100;
    my $first = $reports->take_item;
    my $second = $reports->take_item;

    my @discarded = map { $_->payload->{discarded_events}->@* } $first, $second;
    is_deeply
      [
        length(encode_json($first->payload)) <= 4096,
        $first->payload->{discarded_events}->@* < 100,
        [sort { $a <=> $b } map { $_->{quantity} } @discarded],
        $reports->take_item,
      ],
      [!!1, !!1, [1 .. 100], undef];
  };
};

runtests;
