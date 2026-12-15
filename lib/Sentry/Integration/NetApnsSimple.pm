package Sentry::Integration::NetApnsSimple;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash qw(fieldhash);
use Sentry::Instrumentation qw(guarded);
use Sentry::Internal::JSON qw(decode_json);
use Sentry::Internal::SpanStatus ();
use Sentry::Internal::Try qw(try_catch);

sub origin($self) {
  'auto.http.net_apns_simple';
}

sub instrumentation_class($class) {
  'Sentry::Instrumentation::HttpClient';
}

# The notifications prepared on a Net::APNS::Simple object, in the order
# notify sends them: one by one, each after the response to the previous
# one, as APNs allows one stream per connection
fieldhash my %Prepared;

# Neither adds trace headers: APNs is no service of the application, and
# its trace would end there
sub install($self) {
  $self->patch('Net::APNS::Simple', 'Net::APNS::Simple', prepare => {
    before => \&_new_notification,
    arguments => \&_with_response_callback,
    after => \&_prepared,
    scalar_in_void => true,
  });
  $self->patch('Net::APNS::Simple', 'Net::APNS::Simple', notify => {
    before => \&_sending,
    after => \&_sent,
  });
  return;
}

# Of prepare's arguments, after the object
use constant _CALLBACK => 3;

# prepare($device_token, $payload, $cb), which dies on a payload it cannot
# encode: the notification counts once prepared. Its response arrives in
# notify: it keeps the instrumentation of this call.
sub _new_notification($integration, $context, $apns, $token = undef, @) {
  my $http = $integration->instrumentation($context);
  return {
    apns => $apns,
    notification => {
      http => $http,
      request => _request($http, $apns, $token),
    },
  };
}

sub _with_response_callback($integration, $context, $state, @args) {
  my $notification = $state->{notification};
  my $cb = $args[_CALLBACK];
  $args[_CALLBACK] = sub (@response) {
    _finish($notification, @response);
    $cb->(@response) if ref $cb eq 'CODE';
    _start($notification->{next});
    return;
  };
  return @args;
}

sub _prepared($integration, $context, $state, $outcome) {
  push $Prepared{$state->{apns}}->@*, $state->{notification}
    if $outcome->has_returned;
  return;
}

sub _sending($integration, $context, $apns, @) {
  my $notifications = delete $Prepared{$apns} or return;
  my $parent = $integration->instrumentation($context)->recording_parent(
    scalar $notifications->@*,
  );
  for my $i (0 .. $notifications->$#*) {
    $notifications->[$i]{parent} = $parent;
    $notifications->[$i]{next} = $notifications->[$i + 1];
  }
  _start($notifications->[0]);
  return $notifications;
}

# The notifications without response when notify ends, e.g. because the
# connection failed. Net::APNS::Simple sends those left over with the next
# notify: their responses then get breadcrumbs, no spans in this one's
# trace.
sub _sent($integration, $context, $notifications, $outcome) {
  for my $notification ($notifications->@*) {
    delete $notification->@{qw(parent next)};
    my $span = delete $notification->{span} or next;
    $span->set_status(Sentry::Internal::SpanStatus::ERROR)
      if !$span->has_status;
    $span->end;
  }
  return;
}

sub _start($notification) {
  guarded(sub {
    my $parent = $notification && $notification->{parent} or return;
    $notification->{span} = $notification->{http}->start_child_span(
      $parent,
      sub { $notification->{request}->span_context },
    );
  });
  return;
}

# The response: headers as a list of pairs (:status first), and the body,
# which names the reason of a rejection
sub _finish($notification, $headers = [], $body = undef, @) {
  guarded(sub {
    my %header = ref $headers eq 'ARRAY' ? $headers->@* : ();
    my $status = $header{':status'};
    my $reason =
      defined $body && length $body
        ? try_catch(sub { decode_json($body)->{reason} }, sub ($) { undef })
        : undef;

    my $http = $notification->{http};
    my $span = delete $notification->{span};

    # https://conventions.sentry.dev/attributes/error/#error-type: why APNs
    # rejected it, e.g. BadDeviceToken
    $http->set_attributes($span, { 'error.type' => $reason })
      if defined $reason;
    $http->record_response(
      $span,
      $notification->{request},
      status => $status,
      data => { defined $reason ? ('apns.reason' => $reason) : () },
    );
    $span->end if $span;
  });
  return;
}

# Device tokens identify a user's device: only with send_default_pii
sub _request($http, $apns, $token) {
  my $host = 'api.' . ($apns->development ? 'sandbox.' : '') . 'push.apple.com';
  my $pii = $http->scrubber->send_default_pii;
  return $http->request(
    POST => "https://$host/3/device/" . ($pii && defined $token ? $token : '*'),
  );
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
response and, for rejected notifications, the reason APNs gives (e.g.
C<BadDeviceToken>) as C<error.type>, in the breadcrumb as C<apns.reason>. Notifications without a
response when C<notify> ends (e.g. the connection failed) get the status
C<error>.

The URL names the device token only with L<Sentry::SDK/"send_default_pii">
(C<https://api.push.apple.com/3/device/*> otherwise); the payload is never
recorded. No trace headers are added: APNs is a service of Apple, not of
the application, and does not continue the trace.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.http.net_apns_simple>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
