package Local::IncomingTrace;
use Sentry::Internal::Base;

use Exporter 'import';

# A trace coming in from a head of the organization of DSN, which runs
# another release: its IDs, its headers and what they tell

use constant TRACE_ID => '771a43a4192642f0b136d5159a501700';
use constant SPAN_ID  => 'b0e6f15b45c36b12';
use constant DSN      => 'https://public@o42.ingest.example.com/1';

# The key of the head's project: Relay takes exactly 32 ASCII characters
use constant HEAD_PUBLIC_KEY => 'head' x 8;

use constant
  INCOMING_BAGGAGE => join ',',
  'other=1', 'sentry-trace_id=' . TRACE_ID,
  'sentry-public_key=' . HEAD_PUBLIC_KEY, 'sentry-org_id=42',
  'sentry-release=head%401.0',        'sentry-environment=prod',
  'sentry-transaction=GET%20%2Fhead', 'sentry-sample_rate=0.25',
  'sentry-sample_rand=0.123456',      'sentry-sampled=true';
use constant INCOMING_CONTEXT => {
  trace_id    => TRACE_ID,
  public_key  => HEAD_PUBLIC_KEY,
  org_id      => '42',
  release     => 'head@1.0',
  environment => 'prod',
  transaction => 'GET /head',
  sample_rate => '0.25',
  sample_rand => '0.123456',
  sampled     => 'true',
};

our @EXPORT_OK = qw(TRACE_ID SPAN_ID DSN HEAD_PUBLIC_KEY INCOMING_BAGGAGE
  INCOMING_CONTEXT);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

1;
