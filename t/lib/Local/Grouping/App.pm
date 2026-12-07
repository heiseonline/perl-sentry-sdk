package Local::Grouping::App;
use Sentry::Internal::Base;

use Sentry::SDK;
use Try::Tiny;

# Application code for t/grouping.t, the project root of its tests: the
# only in-app frames. Each sub has two places failing alike but in different
# code, to tell apart in Sentry. Their lines are part of the expectations.

sub capture ($error) {
  Sentry::SDK->capture_exception($error);
  return;
}

sub message () {
  Sentry::SDK->capture_message('stock low');
  return;
}

sub anonymous_subs () {
  my $order   = sub { die "order failed\n" };
  my $payment = sub { die "payment failed\n" };
  eval { $_->(); 1 } or capture($@) for $order, $payment;
  return;
}

sub hard_coded_secret () {
  eval { connect_to(password => 'S3cret!'); 1 } or capture($@);
  return;
}

sub connect_to (%credentials) { die "refused\n" }

sub try_blocks () {
  try { die "order failed\n" } catch   { capture($_) };
  try { die "payment failed\n" } catch { capture($_) };
  return;
}

sub promise_callbacks () {
  require Mojo::Promise;
  my $order   = Mojo::Promise->resolve->then(sub { die "order failed\n" });
  my $payment = Mojo::Promise->resolve->then(sub { die "payment failed\n" });
  $_->catch(\&capture)->wait for $order, $payment;
  return;
}

# Timers due at once run in no particular order: one after the other
sub anyevent_callbacks () {
  require AnyEvent;
  my $order   = sub { die "order failed\n" };
  my $payment = sub { die "payment failed\n" };
  for my $callback ($order, $payment) {
    my $done  = AnyEvent->condvar;
    my $timer = AnyEvent->timer(
      after => 0,
      cb    => sub {
        eval { $callback->(); 1 } or capture($@);
        $done->send;
      },
    );
    $done->recv;
  }
  return;
}

sub mojolicious_app () {
  require Mojolicious;
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->plugin('SentrySDK');
  my $r = $app->routes;
  $r->get('/orders/:id' => sub ($c) { die "order failed\n" });
  $r->any('/payments' => sub ($c) { die "payment failed\n" });
  $r->post('/checkout' => \&_checkout);
  my $admin = $r->under('/admin' => sub ($c) {1});
  $admin->get('/users' => sub ($c) { die "no users\n" });
  my $shared = sub ($c) { die "gone\n" };
  $r->get('/old'   => $shared);
  $r->get('/older' => $shared);
  $app->renderer->paths([__FILE__ =~ s{[^/]+\z}{templates}r]);
  $r->get('/account/coupon' => sub ($c) { $c->render('account/coupon') });
  $r->get('/shop/coupon'    => sub ($c) { $c->render('shop/coupon') });
  return $app;
}

sub _checkout ($c) {
  die "checkout failed\n";
}

1;
