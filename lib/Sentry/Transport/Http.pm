package Sentry::Transport::Http;
use Mojo::Base -base, -signatures;

use HTTP::Status qw(:constants);
use Mojo::IOLoop;
use Mojo::UserAgent;
use Mojo::Util 'dumper';
use Readonly;
use Sentry::Envelope;
use Sentry::Hub;
use Sentry::Logger 'logger';

Readonly my $SENTRY_API_VERSION => '7';

has _http => sub {
  Mojo::UserAgent->new(request_timeout => 5, connect_timeout => 1);
};
has _sentry_client => 'perl-sentry/1.0';
has _headers       => sub ($self) {
  my @header = (
    "Sentry sentry_version=$SENTRY_API_VERSION",
    "sentry_client=" . $self->_sentry_client,
    'sentry_key=' . $self->dsn->user,
  );

  my $pass = $self->dsn->pass;
  push @header, "sentry_secret=$pass" if $pass;

  return {
    'Content-Type'  => 'application/json',
    'X-Sentry-Auth' => join(', ', @header),
  };
};
has _sentry_url => sub ($self) {
  my $dsn = $self->dsn;
  die 'DSN missing' unless $dsn;

  return sprintf('%s://%s%s/api/%d',
    $dsn->protocol, $dsn->host_port, $dsn->path, $dsn->project_id);
};
has dsn => undef;

# Process-wide, so that clients created per request (CGI) share the state
my %Suspended_until;    # sentry URL => epoch
my %Failures;           # sentry URL => consecutive failures
my $Pending = 0;

Readonly my $MAX_BACKOFF         => 300;
Readonly my $DEFAULT_RETRY_AFTER => 60;

sub send ($self, $payload) {
  return unless $self->dsn;
  my $is_transaction = ($payload->{type} // '') eq 'transaction';
  my $endpoint       = $is_transaction ? 'envelope' : 'store';
  my $url            = $self->_sentry_url . "/$endpoint/";

  # A Sentry that is down or rate limits us must not slow down the
  # application with requests that are going to fail anyway
  my $suspended_until = $Suspended_until{ $self->_sentry_url } // 0;
  if ($suspended_until > time) {
    logger->log('Sentry unavailable, dropping event', __PACKAGE__);
    return;
  }

  my @body
    = $is_transaction
    ? (Sentry::Envelope->new(event_id => $payload->{event_id}, body => $payload)
      ->serialize)
    : (json => $payload);

  # In an event loop (e.g. Mojolicious), don't make the request wait
  if (Mojo::IOLoop->is_running) {
    $Pending++;
    $self->_http->post(
      $url => $self->_headers,
      @body,
      sub ($ua, $tx) {
        $Pending--;
        $self->_handle_response($tx);
      }
    );
    return;
  }

  return $self->_handle_response(
    $self->_http->post($url => $self->_headers, @body));
}

sub _handle_response ($self, $tx) {
  my $code = $tx->res->code;

  logger->log(
    sprintf(
      qq{Sentry request done. Payload: \n<<<<<<<<<<<<<<\n%s\n<<<<<<<<<<<<<<\nCode: %s},
      $tx->req->body, $code // 'ERROR'
    ),
    __PACKAGE__
  );

  my $sentry_url = $self->_sentry_url;
  if (!defined $code || $code >= HTTP_INTERNAL_SERVER_ERROR) {
    my $failures = ++$Failures{$sentry_url};
    my $backoff  = 2**$failures;
    $backoff = $MAX_BACKOFF if $backoff > $MAX_BACKOFF;
    $Suspended_until{$sentry_url} = time + $backoff;
    logger->warn('Error: '
        . (($tx->res->error // {})->{message} // $code // 'no response')
        . ", suspending for ${backoff}s");
    return;
  }

  delete $Failures{$sentry_url};

  if ($code == HTTP_TOO_MANY_REQUESTS) {
    my $retry_after = _retry_after($tx->res->headers);
    $Suspended_until{$sentry_url} = time + $retry_after;
    logger->warn("Rate limited, suspending for ${retry_after}s");
    return;
  }

  if ($tx->res->is_error) {
    logger->error($tx->res->body);
    return;
  }

  return $tx->res->json;
}

sub _retry_after ($headers) {
  my $retry_after = $headers->header('Retry-After') // '';
  return $retry_after if $retry_after =~ /^\d+$/;

  # e.g. "60:error;transaction:org, 2700:default:organization"
  my ($seconds) = ($headers->header('X-Sentry-Rate-Limits') // '') =~ /^(\d+)/;
  return $seconds // $DEFAULT_RETRY_AFTER;
}

sub _reset_state ($package) {
  %Suspended_until = %Failures = ();
  return;
}

# Waits up to $timeout seconds for events still being sent in the background.
# Only possible while the event loop is not running, e.g. at exit.
sub flush ($package, $timeout = 2) {
  my $deadline = time + $timeout;
  Mojo::IOLoop->one_tick
    while $Pending > 0 && time < $deadline && !Mojo::IOLoop->is_running;
  return $Pending == 0;
}

# Workers that are stopped gracefully exit normally; give pending events a
# chance. Exits that skip END blocks (POSIX::_exit, kill -9) lose them.
END { __PACKAGE__->flush }

1;
