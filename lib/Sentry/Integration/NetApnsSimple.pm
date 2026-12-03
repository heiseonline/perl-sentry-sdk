package Sentry::Integration::NetApnsSimple;
use Sentry::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash qw(fieldhash);
use Sentry::DataScrubber  ();
use Sentry::JSON          qw(decode_json);
use Sentry::Scope         ();

sub origin ($self) {'auto.http.net_apns_simple'}

# The notifications prepared on a Net::APNS::Simple object, in the order
# notify sends them: one by one, each after the response to the previous
# one, as APNs allows one stream per connection
fieldhash my %Prepared;

# Neither adds trace headers: APNs is no service of the application, and
# its trace would end there
sub install ($self) {
  $self->patch('Net::APNS::Simple', 'Net::APNS::Simple', prepare => \&_prepare);
  $self->patch('Net::APNS::Simple', 'Net::APNS::Simple', notify  => \&_notify);
  return;
}

# prepare($device_token, $payload, $cb), which dies on a payload it cannot
# encode: the notification counts once prepared
sub _prepare ($integration, $orig, $apns, @args) {
  my ($token, undef, $cb) = @args;
  my $notification = Sentry::Integration::Base::guarded(sub {
    return { data => $integration->_request_data($apns, $token) };
  }) or return $orig->($apns, @args);

  $args[2] = sub (@response) {
    $integration->_finish($notification, @response);
    $cb->(@response) if ref $cb eq 'CODE';
    $integration->_start($notification->{next});
    return;
  };
  my $want   = wantarray;
  my @result = $want ? $orig->($apns, @args) : scalar $orig->($apns, @args);
  push $Prepared{$apns}->@*, $notification;
  return $want ? @result : $result[0];
}

sub _notify ($integration, $orig, $apns, @args) {
  my $notifications = delete $Prepared{$apns} or return $orig->($apns, @args);

  Sentry::Integration::Base::guarded(sub {
    my $parent = $integration->tracing && Sentry::Scope->get_active_span;
    for my $i (0 .. $notifications->$#*) {
      $notifications->[$i]{parent} = $parent;
      $notifications->[$i]{next}   = $notifications->[$i + 1];
    }
    $integration->_start($notifications->[0]);
  });

  # The notifications without response when notify ends, e.g. because the
  # connection failed
  return $integration->in_child_span(
    undef,
    {},
    sub ($) { $orig->($apns, @args) },
    sub ($, $error, @) {
      # Net::APNS::Simple sends those left over with the next notify: their
      # responses then get breadcrumbs, no spans in this one's trace
      for my $notification ($notifications->@*) {
        delete $notification->@{qw(parent next)};
        my $span = delete $notification->{span} or next;
        $span->status('internal_error') if !$span->status;
        $span->finish;
      }
    }
  );
}

sub _start ($self, $notification) {
  Sentry::Integration::Base::guarded(sub {
    my $parent = $notification && $notification->{parent} or return;
    my $data   = $notification->{data};
    $notification->{span} = $parent->start_child({
      op          => 'http.client',
      description => "POST $data->{url}",
      origin      => $self->origin,
      data        => {%$data},
    });
  });
  return;
}

# The response: headers as a list of pairs (:status first), and the body,
# which names the reason of a rejection
sub _finish ($self, $notification, $headers = [], $body = undef, @) {
  Sentry::Integration::Base::guarded(sub {
    my %header = ref $headers eq 'ARRAY' ? $headers->@* : ();
    my $status = $header{':status'};
    my $reason
      = defined $body && length $body
      ? eval { decode_json($body)->{reason} }
      : undef;

    if (my $span = delete $notification->{span}) {
      $span->set_http_status($status)           if $status;
      $span->set_data('apns.reason' => $reason) if defined $reason;
      $span->finish;
    }

    $self->add_breadcrumb({
      type     => 'http',
      category => 'http',
      data     => {
        $notification->{data}->%*,
        $status         ? ('http.response.status_code' => 0+ $status) : (),
        defined $reason ? ('apns.reason'               => $reason)    : (),
      },
    })
      if $self->breadcrumbs;
  });
  return;
}

# Device tokens identify a user's device: only with send_default_pii
sub _request_data ($self, $apns, $token) {
  my $host = 'api.' . ($apns->development ? 'sandbox.' : '') . 'push.apple.com';
  my $pii  = Sentry::DataScrubber->from_current_client->send_default_pii;
  return $self->http_request_data(POST => "https://$host/3/device/"
      . ($pii && defined $token ? $token : '*'));
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetApnsSimple - Spans and breadcrumbs for Net::APNS::Simple

=head1 DESCRIPTION

Enabled by default, once L<Net::APNS::Simple> is loaded. Records every
push notification that C<notify> sends to the Apple Push Notification
service as span (op C<http.client>) and breadcrumb (category C<http>), as
the HTTP client integrations do: L<Net::APNS::Simple> speaks HTTP/2 on a
socket of its own, which no other integration sees. A span lasts from the
request to the response of its notification, with the HTTP status of the
response and, for rejected notifications, the reason APNs gives
(C<apns.reason>, e.g. C<BadDeviceToken>). Notifications without a
response when C<notify> ends (e.g. the connection failed) get the status
C<internal_error>.

The URL names the device token only with L<Sentry::SDK/"send_default_pii">
(C<https://api.push.apple.com/3/device/*> otherwise); the payload is never
recorded. No trace headers are added: APNs is a service of Apple, not of
the application, and does not continue the trace.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.net_apns_simple>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
