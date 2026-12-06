use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(log_record log_template metric);
use Local::Match    qw(is_matching number uuid);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

sub import_records () { return 42 }

describe 'Recipe: monitor a cron job' => sub {
  it 'checks in, and links the metric and the log to the run' => sub {
    my $sentry = Sentry::Test->start;
    eval recipe('cron-job') . "\n;1" or die $@;

    my $check_ins = $sentry->check_ins;
    my %check_in  = (
      check_in_id => $check_ins->[0]{check_in_id},
      contexts    =>
        { trace => { trace_id => $check_ins->[0]{contexts}{trace}{trace_id} } },
      environment  => 'production',
      monitor_slug => 'nightly-import',
    );
    is_matching $check_ins,
      [
        {
          %check_in,
          status         => 'in_progress',
          monitor_config => {
            schedule       => { type => 'crontab', value => '0 3 * * *' },
            checkin_margin => 30,
          },
        },
        { %check_in, status => 'ok', duration => number() },
      ];
    my %trace = (trace_id => $check_in{contexts}{trace}{trace_id});
    is_matching $sentry->metrics,
      [metric(counter => 'import.records', 42, {}, %trace)];
    is_matching $sentry->logs,
      [
        log_record(
          info => 'Imported 42 records',
          log_template(
            'Imported %s records',
            { type => 'integer', value => 42 }
          ),
          %trace
        )
      ];
  };
};

runtests;
