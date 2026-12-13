# Answers a run mode dies with, as applications use exceptions for control
# flow: error_mode turns them into the response
package My::Shop::Response;

use strict;
use warnings;

sub new {
  my ($class, %args) = @_;
  return bless { %args }, $class;
}

package My::Shop::Response::Redirect;
our @ISA = ('My::Shop::Response');

sub apply {
  my ($self, $app) = @_;
  $app->header_type('redirect');
  $app->header_props(-url => $self->{url}, -status => '301 Moved Permanently');
  return '';
}

package My::Shop::Response::NotFound;
our @ISA = ('My::Shop::Response');

sub apply {
  my ($self, $app) = @_;
  $app->header_add(-status => '404 Not Found');
  return "not found: $self->{what}";
}

1;
