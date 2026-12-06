use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;
use Sentry::SDK;
use Sentry::Transport::Memory;

# A file of its own: the first event of a process takes data (e.g. of the
# operating system) the later ones reuse
subtest 'hooks see the $@ of the caller, from the first event on' => sub {
  my %seen;
  my $seeing = sub ($name, $result = undef) {
    return sub ($item, @) { $seen{$name} = $@; $result // $item };
  };
  Sentry::SDK->init({
    transport             => Sentry::Transport::Memory->new,
    auto_session_tracking => 0,
    enable_logs           => 1,
    before_send           => $seeing->('before_send'),
    before_breadcrumb     => $seeing->('before_breadcrumb'),
    before_send_log       => $seeing->('before_send_log'),
    before_send_span      => $seeing->('before_send_span'),
    traces_sampler        => $seeing->(traces_sampler => 1),
  });

  local $@ = "earlier\n";
  Sentry::SDK->capture_message('Cart is empty');
  Sentry::SDK->add_breadcrumb({ message => 'clicked' });
  Sentry::SDK->logger->info('Cache warmed up');
  Sentry::SDK->start_span({ name => 'job' })->end;
  Sentry::SDK->flush;

  is_deeply \%seen, {
    map { ($_ => "earlier\n") }
      qw(before_send before_breadcrumb before_send_log before_send_span
      traces_sampler)
  };
};

done_testing;
