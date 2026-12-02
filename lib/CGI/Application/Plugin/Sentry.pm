package CGI::Application::Plugin::Sentry;
use Mojo::Base -strict, -signatures;

use CGI::Application;
use Data::Dumper ();
use HTTP::Status qw(HTTP_FOUND HTTP_OK);
use Readonly;
use Sentry::DataScrubber;
use Sentry::Hub;
use Sentry::Logger 'logger';
use Sentry::SDK;
use Sys::Hostname 'hostname';
use Try::Tiny;

Readonly my $FORM_CONTENT_TYPE =>
  qr{\A(?:application/x-www-form-urlencoded|multipart/form-data)\b}i;
Readonly my $JSON_CONTENT_TYPE => qr{\Aapplication/(?:[\w.-]+\+)?json\b}i;

# Callbacks of the importing class run before those of CGI::Application, in
# particular before cgiapp_prerun, so that everything the application sets
# there ends up in the request scope.
sub import ($package, @) {
  my $caller = caller;
  my $target = $caller->can('add_callback') ? $caller : 'CGI::Application';

  $target->add_callback(prerun   => \&_prerun);
  $target->add_callback(error    => \&_error);
  $target->add_callback(teardown => \&_teardown);
}

sub _prerun ($c, $rm) {
  _guarded(sub {
    # Ends a previous request of this object that died before teardown
    delete $c->{ +__PACKAGE__ };

    _init_once($c->param('sentry_options') // {});
    $c->{ +__PACKAGE__ } = CGI::Application::Plugin::Sentry::Request->start(
      name    => ($c->query->request_method // 'GET') . " $rm",
      runmode => $rm,
      request => _request_data($c->query),
    );
  });
}

# Runs before error_mode. Without error_mode, run() dies right afterwards and
# no other callback is called.
sub _error ($c, $error) {
  _guarded(sub {
    Sentry::Hub->get_current_hub->capture_exception($error,
      { mechanism => { type => 'cgi_application', handled => 0 } });

    my $request = $c->{ +__PACKAGE__ } or return;
    $request->failed(1);
    $request->finish unless $c->error_mode;
  });
}

sub _teardown ($c) {
  my $request = delete $c->{ +__PACKAGE__ } or return;
  _guarded(sub { $request->finish(_http_status($c)) });
}

# Persistent processes (FastCGI, mod_perl) run cgiapp_init for every request.
# Code references are not compared: closures recreated per request would
# otherwise replace the client every time.
{
  my $initialized_with;

  sub _init_once ($options) {
    my $dump = _dump($options);
    return if defined $initialized_with && $dump eq $initialized_with;

    # SDK->init changes the hash it gets
    my %options = $options->%*;
    $options{server_name} //= hostname;
    Sentry::SDK->init(\%options);

    $initialized_with = $dump;
  }
}

sub _dump ($data) {
  local $Data::Dumper::Indent   = 0;
  local $Data::Dumper::Sortkeys = 1;
  local $Data::Dumper::Terse    = 1;

  # The XS version quotes numbers depending on how they were used last
  local $Data::Dumper::Useperl = 1;

  return Data::Dumper::Dumper($data);
}

sub _http_status ($c) {
  my $type = $c->header_type;

  # The application prints its headers itself
  return undef if $type eq 'none';

  my %props = $c->header_props;
  my ($status) = map { $props{$_} } grep {/\A-?status\z/i} keys %props;
  return $1 if defined $status && $status =~ /\A\s*(\d{3})/;

  return $type eq 'redirect' ? HTTP_FOUND : HTTP_OK;
}

# A failing SDK must not change what the application does
sub _guarded ($cb) {
  try {
    $cb->();
  } catch {
    logger->error("Sentry::SDK failed: $_");
  };
  return;
}

sub _request_data ($query) {
  my $scrubber     = Sentry::DataScrubber->from_current_client;
  my %query_string = map { ($_ => _single_or_list([$query->url_param($_)])) }
    grep {defined} $query->url_param;
  my %headers = map { ($_ => $query->http($_)) } $query->http;

  return {
    url          => $scrubber->url($query->url(-path_info => 1)),
    method       => $query->request_method,
    query_string => $scrubber->params(\%query_string),
    data         => _body($query, $scrubber),
    cookies      =>
      $scrubber->cookies({ map { ($_ => $query->cookie($_)) } $query->cookie }),
    headers => $scrubber->headers(\%headers),
    env     => $scrubber->env(\%ENV),
  };
}

# Like the official SDKs: form parameters and JSON only, never raw bodies
sub _body ($query, $scrubber) {
  my $method = uc($query->request_method // 'GET');
  return undef if $method eq 'GET' || $method eq 'HEAD';

  my $content_type = $query->content_type // '';

  # CGI keeps other bodies as a whole in POSTDATA, PUTDATA or PATCHDATA
  return $scrubber->json_body(scalar $query->param("${method}DATA"))
    if $content_type =~ $JSON_CONTENT_TYPE;

  return undef unless $content_type =~ $FORM_CONTENT_TYPE;

  # Uploads are file handles; their content is never sent
  my %form = map {
    my @values = grep { !ref } _multi_param($query, $_);
    @values ? ($_ => _single_or_list(\@values)) : ()
  } $query->param;

  return $scrubber->body(\%form);
}

# CGI warns about param() in list context since 4.08, multi_param() is newer
sub _multi_param ($query, $name) {
  return $query->can('multi_param')
    ? $query->multi_param($name)
    : $query->param($name);
}

sub _single_or_list ($values) {
  return $values->@* == 1 ? $values->[0] : $values;
}

package CGI::Application::Plugin::Sentry::Request;
use Mojo::Base -base, -signatures;

use Sentry::Hub;
use Sentry::SDK;
use Sentry::Tracing::Status;
use Try::Tiny;

has 'depth';
has failed   => 0;
has finished => 0;
has 'transaction';

# The scope stays current until finish(), as CGI::Application offers hooks
# only, no way to wrap the request
sub start ($class, %args) {
  my $hub  = Sentry::Hub->get_current_hub;
  my $self = $class->new(depth => scalar $hub->scopes->@*);

  $hub->push_scope;
  my $transaction = Sentry::SDK->start_transaction({
    name => $args{name}, op => 'http.server', request => $args{request}, });
  $self->transaction($transaction);

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_tags({ runmode => $args{runmode} });
    $scope->set_transaction_name($args{name});
    $scope->set_span($transaction);
  });

  return $self;
}

sub finish ($self, $http_status = undef) {
  return if $self->finished;
  $self->finished(1);

  # A scope left on the stack would leak into all later requests of a
  # persistent process
  try {
    my $transaction = $self->transaction or return;
    $transaction->set_http_status($http_status) if $http_status;
    $transaction->status(Sentry::Tracing::Status->InternalError)
      if $self->failed;
    $transaction->finish;
  } finally {
    # Also drops scopes the application pushed and did not pop
    my $hub = Sentry::Hub->get_current_hub;
    $hub->pop_scope while $hub->scopes->@* > $self->depth;
  };
}

# Requests that died outside of the run mode (e.g. in cgiapp_prerun or
# error_mode) reach neither the error nor the teardown callback
sub DESTROY ($self) {
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT' || $self->finished;

  local ($@, $!, $?);
  $self->failed(1);
  CGI::Application::Plugin::Sentry::_guarded(sub { $self->finish });
}

1;

=encoding utf8

=head1 NAME

CGI::Application::Plugin::Sentry - Sentry plugin for CGI::Application

=head1 SYNOPSIS

  package My::App;
  use parent 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  sub cgiapp_init ($self) {
    $self->param(sentry_options => {
      dsn                => 'https://key@sentry.example.com/1',
      traces_sample_rate => 0.1,
    });
  }

=head1 DESCRIPTION

Reports exceptions of run modes and records a transaction per request.

Load the plugin in your application class (or a common base class) after
declaring C<CGI::Application> as base class. Its callbacks then run before
those of C<CGI::Application>, e.g. before C<cgiapp_prerun>. Loaded elsewhere,
it registers its callbacks for all C<CGI::Application> classes, after
C<cgiapp_prerun>.

=head2 Initialization

The SDK is initialized with the application parameter C<sentry_options> (see
L<Sentry::SDK/"init">) at the first request. Persistent processes (FastCGI,
mod_perl) initialize it again only when the options change. Options are
compared by value; code references (e.g. C<before_send>) are considered
equal, so recreating closures per request does no harm, but a changed
callback alone is not picked up. C<server_name> defaults to the host name.

=head2 Requests

Every request runs in its own scope, pushed in the C<prerun> callback (before
C<cgiapp_prerun> if the plugin is loaded in the application class) and
popped when the request ends. Tags, breadcrumbs etc. set during the request
stay in that scope. C<cgiapp_init> and C<setup> run before it exists: set
request specific data such as the user in C<cgiapp_prerun> or later, in a
persistent process it would be kept for all later requests otherwise.

The transaction is named after the request method and run mode (e.g.
C<GET show>) and gets the HTTP status from C<header_props> (C<-status>,
default 200, or 302 for redirects). With C<header_type('none')> the status is
unknown and not set.

Request data contains form parameters (C<application/x-www-form-urlencoded>,
C<multipart/form-data> without uploads) and JSON bodies, filtered by
L<Sentry::DataScrubber> and limited by C<max_request_body_size>. Other
bodies are never sent.

=head2 Errors

Exceptions of run modes are captured as unhandled (mechanism
C<cgi_application>), whether C<error_mode> handles them or not. The
transaction gets the status C<internal_error>.

Exceptions outside of run modes (e.g. in C<cgiapp_prerun> or C<error_mode>)
are not captured, as C<CGI::Application> offers no hook for them. Their
request ends with C<internal_error> once the application object is destroyed.

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::DataScrubber>.

=cut
