use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Process ();
use Sentry::Internal::SpanStatus;
use Sentry::Internal::TransactionSource;
use Sentry::SDK;
use Sentry::Severity;
use Sentry::Test;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData::Env;

# The envelopes as the SDK sends them, byte by byte, against the files in
# t/golden/envelopes: a change of the wire format shows up as a diff there.
# After an intended change, write the files anew and review the diff:
#
#   UPDATE_GOLDEN_FILES=1 prove -l t/envelope-golden.t
#   git diff t/golden/envelopes
#
# Only the envelope format is compared this way; the content of events is
# tested where it is made. What differs per machine or run is fixed: the
# time and ids (Sentry::Test::Clock and ::Ids), the sample_rand of traces
# (srand), the contexts of the system and the SDK's version.

use constant {
  DIR   => "$FindBin::RealBin/golden/envelopes",
  EPOCH => 1_767_225_600,                          # 2026-01-01T00:00:00Z
};

my ($sentry, $clock, $ids);

# The envelope of the given item type that $code made the SDK send
sub envelope_of ($type, $code) {
  $code->();
  Sentry::SDK->flush;    # what waits for its batch, too
  my @envelopes = grep { $_->items->[0]->type eq $type } $sentry->envelopes->@*;
  die "Expected one $type envelope, got " . @envelopes . "\n"
    if @envelopes != 1;
  return $envelopes[0]->serialize;
}

sub matches_golden_file ($name, $bytes) {
  my $file = DIR . "/$name.envelope";
  if ($ENV{UPDATE_GOLDEN_FILES}) {
    open my $out, '>:raw', $file or die "$file: $!";
    print {$out} $bytes;
    close $out or die "$file: $!";
    return pass("wrote $file");
  }

  open my $in, '<:raw', $file
    or die "$file: $! (UPDATE_GOLDEN_FILES=1 writes it)\n";
  my $golden = do { local $/ = undef; <$in> };
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  is_deeply [split /\n/, $bytes, -1], [split /\n/, $golden, -1],
    "$name.envelope, line by line"
    or diag 'Intended? UPDATE_GOLDEN_FILES=1 prove -l t/envelope-golden.t';
  return;
}

describe 'The envelope of' => sub {
  around sub ($example) {
    local $Sentry::SDK::Version::VERSION = '0.0.0';
    $example->();
  };

  before each => sub {
    # A program just started, until a case serves a request
    Sentry::Internal::Process->reset_for_tests;
    srand 1;
    $clock  = Sentry::Test::Clock->freeze(EPOCH);
    $ids    = Sentry::Test::Ids->sequential;
    $sentry = Sentry::Test->start({
      dsn                  => 'https://public@sentry.example.com/1',
      release              => 'shop@1.0',
      environment          => 'golden',
      server_name          => 'golden-host',
      default_integrations => 0,
      traces_sample_rate   => 1,
    })->reset;
    Sentry::SDK->set_context(os      => { name => 'GoldenOS', version => '1' });
    Sentry::SDK->set_context(runtime => { name => 'perl',     version => '5' });
    $sentry->clear;
  };

  after each => sub {
    Sentry::Test->stop;
    $sentry->clear;
    $clock->unfreeze;
    $ids->restore;
  };

  it 'an event' => sub {
    matches_golden_file(
      event => envelope_of(
        event => sub {
          Sentry::SDK->set_tag(shop => 'books');
          Sentry::SDK->set_user({ id => 42 });
          Sentry::SDK->add_breadcrumb({ message => 'Cart opened' });
          $clock->advance(0.5);
          Sentry::SDK->capture_message("Bestellung \x{fc}ber 42 \x{20ac}",
            Sentry::Severity::WARNING);
        }
      )
    );
  };

  it 'an event with attachments' => sub {
    matches_golden_file(
      'event-attachments' => envelope_of(
        event => sub {
          Sentry::SDK->with_scope(sub ($scope) {
            $scope->add_attachment(
              { bytes => "line 1\nline 2\n", filename => 'log.txt' });
            $scope->add_attachment({
              bytes        => "\x00\x01\n\xff",
              filename     => 'dump.bin',
              content_type => 'application/octet-stream'
            });
            Sentry::SDK->capture_message('With attachments');
          });
        }
      )
    );
  };

  it 'the spans of a job' => sub {
    matches_golden_file(
      spans => envelope_of(
        span => sub {
          Sentry::SDK->set_tag(shop => 'books');
          Sentry::SDK->set_user({ id => 42 });
          my $job = Sentry::SDK->start_span({
            name       => 'nightly import',
            attributes => { 'sentry.op' => 'queue.process' },
          });
          $clock->advance(0.25);
          my $query = Sentry::SDK->start_span({
            name       => 'SELECT * FROM cart',
            attributes =>
              { 'sentry.op' => 'db', 'db.system.name' => 'sqlite' },
          });
          $clock->advance(0.5);
          $query->set_status(Sentry::Internal::SpanStatus::ERROR);
          $query->end;
          $job->end;
        }
      )
    );
  };

  it 'the spans of a request' => sub {
    matches_golden_file(
      'spans-request' => envelope_of(
        span => sub {
          Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
            my $request = Sentry::Instrumentation::Web::Request->begin(
              name   => 'GET /cart',
              source => Sentry::Internal::TransactionSource::ROUTE,
              data   => Sentry::Instrumentation::Web::RequestData::Env->new(
                environment => {
                  REQUEST_METHOD  => 'GET',
                  REQUEST_URI     => '/cart?page=2',
                  QUERY_STRING    => 'page=2',
                  HTTP_HOST       => 'shop.example.com',
                  HTTP_USER_AGENT => 'Golden/1.0',
                }
              ),
            );
            $clock->advance(0.5);
            $request->finish(200);
            $request->release;
          });
        }
      )
    );
  };

  it 'a check-in' => sub {
    matches_golden_file(
      'check-in' => envelope_of(
        check_in => sub {
          Sentry::SDK->capture_check_in({
            monitor_slug => 'nightly', status => 'ok', duration => 2.5 });
        }
      )
    );
  };

  it 'the session of a program' => sub {
    matches_golden_file(
      session => envelope_of(
        session => sub {
          $clock->advance(3);
          Sentry::SDK->close;
        }
      )
    );
  };

  it 'the counts of request sessions' => sub {
    matches_golden_file(
      sessions => envelope_of(
        sessions => sub {
          Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
            my $request = Sentry::Instrumentation::Web::Request->begin(
              name   => 'GET /',
              source => Sentry::Internal::TransactionSource::URL
            );
            $request->finish(200);
            $request->release;
          });
        }
      )
    );
  };

  it 'logs' => sub {
    matches_golden_file(
      logs => envelope_of(
        log => sub {
          Sentry::SDK->logger->info('Order %s placed', [42]);
          Sentry::SDK->logger->warn('Stock low');
        }
      )
    );
  };

  it 'metrics' => sub {
    matches_golden_file(
      metrics => envelope_of(
        trace_metric => sub {
          Sentry::SDK->metrics->count('orders', 2);
          Sentry::SDK->metrics->distribution('basket.size', 3.5,
            { unit => 'item' });
        }
      )
    );
  };

  it 'feedback' => sub {
    matches_golden_file(
      feedback => envelope_of(
        feedback => sub {
          Sentry::SDK->capture_feedback(
            { message => 'The cart is empty', name => 'Jane' });
        }
      )
    );
  };
};

runtests;
