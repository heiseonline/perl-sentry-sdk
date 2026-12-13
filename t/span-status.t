use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::SpanStatus;
use Sentry::SDK;
use Sentry::Test;

describe 'Sentry::Internal::SpanStatus' => sub {
  it 'is an error for 4xx and 5xx responses' => sub {
    is_deeply
      [
        map { Sentry::Internal::SpanStatus->from_http($_)->value }
          200,
          302,
          399,
          400,
          404,
          500,
          599,
      ],
      [qw(ok ok ok error error error error)];
  };

  it 'is an error for what failed' => sub {
    is_deeply
      [
        map { Sentry::Internal::SpanStatus->from_failed($_)->value }
          !!1,
          !!0,
          undef,
      ],
      [qw(error ok ok)];
  };

  # Applications compare them with eq
  it 'leaves the SDK as plain strings' => sub {
    my @hooked;
    my $sentry = Sentry::Test->start({
      traces_sample_rate => 1,
      before_send_span => sub ($span, $) {
        push @hooked, [ref \$span->{status}, $span->{status}];
        return $span;
      },
    });
    my $root = Sentry::SDK->start_span({ name => 'job' });
    my $child = Sentry::SDK->start_span({ name => 'step' });
    $child->set_http_status(503);
    $root->set_status(Sentry::Internal::SpanStatus::OK);
    my @got = map { [ref \$_->get_status, $_->get_status] } $child, $root;
    $_->end for $child, $root;
    $sentry->spans;
    $sentry->stop;

    is_deeply [\@got, \@hooked],
      [([[SCALAR => 'error'], [SCALAR => 'ok']]) x 2];
  };
};

runtests;
