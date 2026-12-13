use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::SDK;
use Sentry::Test;

# Applications hand over numbers read from text (configuration, headers,
# regex captures) and text they computed with: perl holds both ways, and
# the JSON codecs write what perl holds. The SDK takes values as what
# Sentry expects them to be where they enter it.

# Text that was compared or computed with, e.g. $id > 0
sub used_as_number($text) {
  my $unused = $text + 0;
  return $text;
}

my $sentry;

# The JSON of the first event's fields
sub sent(@fields) {
  my $event = decode_json(encode_json($sentry->events->[0]));
  return encode_json({ map { ($_ => $event->{$_}) } @fields });
}

describe 'Values as sent:' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({
      dsn => 'https://public@sentry.example.com/1',
      traces_sample_rate => 1,
    })->reset;
    $sentry->clear;
  };

  after each => sub { Sentry::Test->stop };

  it 'a user id of digits is text' => sub {
    Sentry::SDK->set_user({ id => 42, username => 'jane' });
    Sentry::SDK->capture_message('hi');
    is encode_json($sentry->events->[0]{user}), '{"id":"42","username":"jane"}';
  };

  it 'a message of digits is text' => sub {
    Sentry::SDK->capture_message(used_as_number('404'));
    Sentry::SDK->capture_message(used_as_number('404'), [used_as_number('1')]);
    is_deeply
      [
        map {
          encode_json($_->{message} // $_->{logentry}{message})
        } $sentry->events->@*,
      ],
      ['"404"', '"404"'];
  };

  it 'a span name of digits is text' => sub {
    Sentry::SDK->start_span({ name => used_as_number('42') }, sub ($) {});
    is encode_json($sentry->spans->[0]{name}), '"42"';
  };

  it 'a transaction name of digits is text' => sub {
    Sentry::SDK->start_span({ name => 'job' }, sub ($) {
      Sentry::SDK->get_isolation_scope->set_transaction_name(
        used_as_number('7'),
      );
      Sentry::SDK->capture_message('in');
    });
    is encode_json($sentry->events->[0]{transaction}), '"7"';
  };

  it 'a breadcrumb timestamp read from text is a number' => sub {
    Sentry::SDK->add_breadcrumb({
      message => 'Cart opened',
      timestamp => '1767225600.5',
    });
    Sentry::SDK->capture_message('hi');
    is encode_json($sentry->events->[0]{breadcrumbs}{values}[0]{timestamp}),
      '1767225600.5';
  };
};

runtests;
