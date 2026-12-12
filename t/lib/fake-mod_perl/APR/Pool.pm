package APR::Pool;
use Sentry::Internal::Base -base;

has cleanups => (is => 'lazy', default => sub { [] });

sub cleanup_register ($self, $cb, $data = undef) {
  push $self->cleanups->@*, [$cb, $data];
  return;
}

# When the request ends, last registered first
sub destroy ($self) {
  $_->[0]->($_->[1]) for reverse splice $self->cleanups->@*;
  return;
}

1;
