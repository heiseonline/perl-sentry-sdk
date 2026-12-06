use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

# Optional, as for the integration's own tests
BEGIN {
  require Test::More;
  Test::More::plan(skip_all => 'Log::Log4perl is not installed')
    if !eval { require Log::Log4perl; 1 };
}

use Local::Cookbook qw(log_record);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

Log::Log4perl->init(\<<'CONF');
log4perl.rootLogger = INFO, Memory
log4perl.appender.Memory        = Log::Log4perl::Appender::String
log4perl.appender.Memory.layout = Log::Log4perl::Layout::SimpleLayout
CONF

describe 'Recipe: send Log4perl warnings as Sentry logs' => sub {
  it 'sends the warnings, linked to the trace of the request' => sub {
    eval recipe('log4perl-logs') . "\n;1" or die $@;
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $logger = Log::Log4perl->get_logger('Shop.Stock');

    my $request = Sentry::SDK->start_span({ name => 'POST /orders' });
    $logger->info('Order placed');
    $logger->warn('Stock low for item 7');
    $request->end;

    is_matching $sentry->logs,
      [
        log_record(
          warn => 'Stock low for item 7',
          {
            'logger.name'   => { type => 'string', value => 'Shop.Stock' },
            'sentry.origin' =>
            { type => 'string', value => 'auto.log.log4perl' },
          },
          $request->get_trace_context->%*,
        )
      ];
  };
};

runtests;
