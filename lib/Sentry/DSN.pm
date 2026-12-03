package Sentry::DSN;
use Sentry::Base -base;

use Sentry::URL ();

has _url     => undef;
has protocol => sub ($self) { $self->_url->protocol };
has user     => sub ($self) { $self->_parse_user($self->_url->userinfo // '') };
has pass     => sub ($self) { $self->_parse_pass($self->_url->userinfo // '') };
has host     => sub ($self) { $self->_url->host };
has port     => sub ($self) { $self->_url->port };
has path     => sub ($self) { $self->_parse_path($self->_url->path // '') };
has project_id =>
  sub ($self) { $self->_parse_project_id($self->_url->path // '') };
has host_port => sub ($self) { $self->_url->host_port };

# Sentry's SaaS hosts name the organization: o123.ingest.sentry.io
has org_id => sub ($self) { ($self->host // '') =~ /\Ao(\d+)\./ ? $1 : undef };

sub parse ($package, $url) {
  return $url && Sentry::DSN->new(_url => Sentry::URL->parse($url));
}

# The secret key is deprecated and must not be sent along with events
sub to_public_string ($self) {
  my $userinfo = $self->_url->userinfo;
  return $self->_url->clone(
    userinfo => defined $userinfo ? $userinfo =~ s/:.*//sr : undef)
    ->to_string;
}

sub _parse_user ($self, $auth) {
  my ($user) = split /:/, $auth, 2;
  return defined $user ? Sentry::URL::unescape($user) : undef;
}

sub _parse_pass ($self, $auth) {
  my (undef, $pass) = split /:/, $auth, 2;
  return defined $pass ? Sentry::URL::unescape($pass) : undef;
}

sub _parse_path ($self, $path) {
  if ($path =~ m{\A (.+) / \d+ \z}xms) {
    return $1;
  }

  return '';
}

sub _parse_project_id ($self, $path) {
  if ($path =~ m{(\d+) /? \z}xms) {
    return $1;
  }

  return undef;
}

1;
