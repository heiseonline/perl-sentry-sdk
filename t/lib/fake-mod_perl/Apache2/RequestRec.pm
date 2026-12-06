package Apache2::RequestRec;
use Sentry::Internal::Base -base;

use APR::Pool  ();
use APR::Table ();

has method         => 'GET';
has unparsed_uri   => '/';
has status         => 200;
has handler        => 'perl-script';
has is_initial_req => 1;
has next           => undef;           # the request of an internal redirect
has pool           => sub { APR::Pool->new };
has headers_in     => sub { APR::Table->new };
has notes          => sub { APR::Table->new };
has connection     => sub { Apache2::Connection->new };
has handlers       => sub { {} };
has _pnotes        => sub { {} };

sub args ($self) {
  my (undef, $query) = split /\?/, $self->unparsed_uri, 2;
  return $query;
}

sub pnotes ($self, $key, @value) {
  $self->_pnotes->{$key} = $value[0] if @value;
  return $self->_pnotes->{$key};
}

sub push_handlers ($self, $phase, $handler) {
  push $self->handlers->{$phase}->@*, $handler;
  return 1;
}

sub construct_url ($self, $path) {
  return 'http://' . $self->get_server_name . $path;
}

sub get_server_name ($self) {'example.com'}
sub get_server_port ($self) {80}

package Apache2::Connection;
use Sentry::Internal::Base -base;

has aborted   => 0;
has client_ip => '192.0.2.1';

1;
