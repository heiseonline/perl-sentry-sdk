use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(debug_log_of stderr_of);
use Sentry::Internal::TransactionSource;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;

use constant WARNING => qq{[Sentry] WARNING: Taking the transaction source }
  . qq{"bogus" as custom: one of custom, route, view, component, task, url\n};

describe 'Sentry::Internal::TransactionSource' => sub {
  it 'ranks names by how telling they are' => sub {
    my @sources = Sentry::Internal::TransactionSource->all;
    is_deeply [
      map {
        my $source = $_;
        [$source->value => scalar grep { $source->outranks($_) } @sources]
      } @sources
      ],
      [
        [custom    => 5],
        [route     => 4],
        [view      => 1],
        [component => 1],
        [task      => 1],
        [url       => 0]
      ];
  };

  it 'takes custom for none, and for unknown ones with a warning' => sub {
    my @sources;
    my $stderr = stderr_of {
      @sources
        = map { Sentry::Internal::TransactionSource->of($_)->value } undef,
        'route', Sentry::Internal::TransactionSource::URL, 'bogus';
    };
    is_deeply [\@sources, $stderr], [[qw(custom route url custom)], WARNING];
  };

  # Applications compare them with eq
  it 'leaves the SDK as plain strings, whatever was given' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $root   = Sentry::SDK->start_span({ name => 'job' });
    my @seen;
    for my $source (Sentry::Internal::TransactionSource::ROUTE, 'view') {
      Sentry::SDK->set_transaction_name('GET /users/:id', $source);
      push @seen,
        map { [ref \$_, $_] }
        Sentry::Scope->get_isolation_scope->transaction_source,
        $root->name_source, $root->get_attribute('sentry.segment.name.source');
    }
    $root->end;
    $sentry->stop;

    is_deeply \@seen, [([SCALAR => 'route']) x 3, ([SCALAR => 'view']) x 3];
  };

  it 'is strict where applications give it' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $root   = Sentry::SDK->start_span({ name => 'job' });
    my $stderr = debug_log_of {
      Sentry::SDK->set_transaction_name('checkout', 'bogus');
      $root->set_name('checkout', 'bogus');
      $root->set_attribute('sentry.segment.name.source' => 'bogus');
    };
    my @sources = (
      Sentry::Scope->get_isolation_scope->transaction_source,
      $root->name_source
    );
    $root->end;
    $sentry->stop;

    is_deeply [\@sources, $stderr], [[qw(custom custom)], WARNING x 3];
  };

  it 'is strict in the attributes of a root span, which the sampler sees' =>
    sub {
      my @sampled;
      my $sentry = Sentry::Test->start({
        traces_sampler => sub ($context) {
          push @sampled, $context->{transaction_context}{source};
          return 1;
        },
      });
      my $root;
      my $log = debug_log_of {
        $root = Sentry::SDK->start_span({
          name       => 'job',
          attributes => { 'sentry.segment.name.source' => 'bogus' }
        });
      };
      my $source = $root->name_source;
      $root->end;
      $sentry->stop;

      is_deeply [\@sampled, $source, $log], [['custom'], 'custom', WARNING];
    };

  it 'is not asked for when the name is removed' => sub {
    my $log = debug_log_of {
      Sentry::Scope->get_isolation_scope->set_transaction_name(undef,
        'bogus');
    };
    is_deeply [$log, Sentry::Scope->get_isolation_scope->transaction_source],
      ['', undef];
  };
};

runtests;
