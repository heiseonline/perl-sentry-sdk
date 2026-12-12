package Fixture::Mojolicious;
use Mojo::Base 'Mojolicious::Controller', -signatures;

# Fixture of t/mojolicious-plugin-sentry-sdk.t: the hook and actions that
# fail. The test asserts their lines literally; change both together.

use Mojo::Exception;
use Sentry::SDK;

# The before_dispatch hook, anonymous as applications add them
sub before_dispatch_hook () {
  return sub ($c) {
    my $path = $c->req->url->path->to_string;
    die 'hook boom' if $path eq '/hook-dies';
    Sentry::SDK->get_isolation_scope->set_transaction_name('GET My::Page')
      if $path eq '/renamed-in-hook';
    Sentry::SDK->add_breadcrumb({ category => 'hook', message => $path });
  };
}

sub dies ($self) {
  my $order_id = 42;
  die 'boom';
}

sub throws ($self) {
  Mojo::Exception->throw('thrown');
}

# The same message, thrown at another place
sub error_page_fails_alike ($self) {
  my $kind = $self->param('kind');
  $self->stash(error_page_fails => sub { unavailable_in_page($kind) });
  unavailable_in_action($kind);
}

sub unavailable_in_action ($kind) {
  $kind eq 'string'
    ? die "unavailable\n"
    : Mojo::Exception->throw('unavailable');
}

sub unavailable_in_page ($kind) {
  $kind eq 'string'
    ? die "unavailable\n"
    : Mojo::Exception->throw('unavailable');
}

sub error_page_fails ($self) {
  $self->stash(
    error_page_fails => sub {
      die 'error page failed';
    }
  );
  die 'boom';
}

1;
