use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../lib",
  "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Conformance                         qw(conforms);
use Sentry::Envelope::Item                     ();
use Sentry::Internal::DataCategory             ();
use Sentry::Instrumentation::Web::Request      ();
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND);
use Sentry::SDK;
use Sentry::Test;

# Every item type the SDK sends, made the way applications make them: their
# numbers read from text (configuration, %ENV, headers, regex captures), so
# perl holds them as strings, and their strings of digits used as numbers
# somewhere, so perl holds them as numbers too. What Sentry gets must still
# be what its schemas say.

# Text, as read from a configuration file or a header
sub text ($value) { return "$value" }

# Text that was compared or computed with, e.g. $release > 1
sub used_as_number ($value) {
  my $text   = "$value";
  my $unused = $text +0;
  return $text;
}

my $sentry;

# The envelopes with an item of $type that $code made the SDK send
sub envelopes_of ($type, $code) {
  $code->();
  Sentry::SDK->flush;
  my @envelopes = grep {
    my $envelope = $_;
    grep { $_->type eq $type } $envelope->items->@*
  } $sentry->envelopes->@*;
  die "No $type envelope\n" if !@envelopes;
  return map { $_->serialize } @envelopes;
}

describe 'What the SDK sends conforms to the schemas:' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({
      dsn                => 'https://public@sentry.example.com/1',
      release            => used_as_number('2'),
      environment        => used_as_number('7'),
      traces_sample_rate => text('1'),
    })->reset;
    $sentry->clear;
  };

  after each => sub {
    Sentry::Test->stop;
  };

  it 'an error with tags, user, extra and breadcrumbs' => sub {
    conforms($_, 'event') for envelopes_of(
      event => sub {
        my ($shop) = 'shop=42' =~ /=(\d+)/;
        Sentry::SDK->set_tag(shop  => used_as_number($shop));
        Sentry::SDK->set_tag(build => text('1.10'));
        Sentry::SDK->set_user({ id => used_as_number('007') });
        Sentry::SDK->set_extra(limit => text('500'));
        Sentry::SDK->set_context(cart => { items => text('3') });
        Sentry::SDK->add_breadcrumb({
          message   => 'Cart opened',
          timestamp => text('1767225600.5'),
          data      => { items => text('3') },
        });
        eval { die "Out of stock\n" };
        Sentry::SDK->capture_exception($@);
      }
    );
  };

  it 'a message' => sub {
    conforms($_, 'event') for envelopes_of(
      event => sub {
        Sentry::SDK->capture_message(used_as_number('404'), text('warning'));
      }
    );
  };

  it 'feedback' => sub {
    conforms($_, 'feedback') for envelopes_of(
      feedback => sub {
        Sentry::SDK->capture_feedback(
          { message => used_as_number('42'), name => text('Jane') });
      }
    );
  };

  it 'a check-in with its monitor' => sub {
    conforms($_, 'check_in') for envelopes_of(
      check_in => sub {
        Sentry::SDK->capture_check_in(
          {
            monitor_slug => text('nightly'),
            status       => 'ok',
            duration     => text('2.5'),
          },
          {
            schedule =>
              { type => 'interval', value => text('5'), unit => 'minute' },
            checkin_margin     => text('2.0'),
            max_runtime        => 30 / 2,
            recovery_threshold => used_as_number('3'),
          }
        );
      }
    );
  };

  it 'the session of a program' => sub {
    conforms($_, 'session') for envelopes_of(
      session => sub {
        Sentry::SDK->close;
      }
    );
  };

  it 'the counts of request sessions' => sub {
    conforms($_, 'sessions') for envelopes_of(
      sessions => sub {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = Sentry::Instrumentation::Web::Request->begin(
            name   => 'GET /',
            source => 'url'
          );
          $request->finish(text('200'));
          $request->release;
        });
      }
    );
  };

  it 'spans with attributes' => sub {
    conforms($_, 'span') for envelopes_of(
      span => sub {
        my ($status) = 'HTTP/1.1 503 Service Unavailable' =~ / (\d+) /;
        Sentry::SDK->start_span(
          {
            name       => used_as_number('42'),
            attributes => {
              'sentry.op'  => 'http.client',
              'cart.items' => used_as_number('3'),
              'cart.total' => 19.99 * 3,
            },
          },
          sub ($span) {
            $span->set_http_status($status);
            $span->set_attribute('retry.count' => 3 / 3);
          }
        );
      }
    );
  };

  # The attributes the SDK sets itself must be of the type sentry-conventions
  # gives them (conforms checks), also where they come from text
  it 'the spans of a request and its queries' => sub {
    require DBI;
    conforms($_, 'span') for envelopes_of(
      span => sub {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = Sentry::Instrumentation::Web::Request->begin(
            name   => 'GET /cart/:id',
            source => 'route',
          );
          my $dbh = DBI->connect('dbi:SQLite::memory:', '', '',
            { RaiseError => 1, PrintError => 0 });
          $dbh->do('CREATE TABLE cart (id INTEGER, items INTEGER)');
          $dbh->do('INSERT INTO cart VALUES (?, ?)',
            undef, text('42'), text('3'));
          $dbh->selectall_arrayref('SELECT items FROM cart WHERE id = ?',
            undef, used_as_number('42'));
          my ($status) = 'Status: 200 OK' =~ /(\d+)/;
          $request->finish($status);
          $request->release;
        });
      }
    );
  };

  it 'logs' => sub {
    conforms($_, 'log') for envelopes_of(
      log => sub {
        my ($order) = 'order 42' =~ /(\d+)/;
        Sentry::SDK->logger->info('Order %s placed',
          [used_as_number($order)]);
        Sentry::SDK->logger->warn('Stock %s', [10 / 4],
          { 'cart.items' => text('3') });
      }
    );
  };

  it 'metrics' => sub {
    conforms($_, 'trace_metric') for envelopes_of(
      trace_metric => sub {
        Sentry::SDK->metrics->count('orders', text('2'));
        Sentry::SDK->metrics->gauge('queue.size', used_as_number('7'));
        Sentry::SDK->metrics->distribution('basket.value', text('19.99'),
          { unit => 'euro' });
      }
    );
  };

  it 'a client report' => sub {
    my $reports = Sentry::Internal::Transport::ClientReports->new;
    $reports->record(BEFORE_SEND, Sentry::Internal::DataCategory::ERROR,
      text('3'));
    $reports->record(BEFORE_SEND, Sentry::Internal::DataCategory::SPAN,
      6 / 2);
    my $envelope = Sentry::Envelope->new(headers => {});
    $envelope->add_item($reports->take_item);
    conforms($envelope->serialize, 'client_report');
  };
};

runtests;
