package Sentry::Internal::Integration::NetCmd;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();
use Sentry::Severity             ();

use Scalar::Util qw(blessed);

# Its wrappers sit between the application and libnet: croak of the client
# (e.g. on wrong arguments) reports the application's line, as without the
# SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The category of the breadcrumbs, e.g. ftp
sub protocol ($self) {
  die ref($self) . ' must implement protocol()';
}

# The op of the spans
sub op ($self) { $self->protocol . '.client' }

# Records the connection (new) and the given methods of $class, a Net::Cmd
# client: $methods->{$name} = { describe => sub ($instrumentation, $name,
# $client, @args) {...}, breadcrumb => $bool }, described by their name
# without describe. describe gets the instrumentation of the call: what it
# shows depends on the options of its client. A method fails if it leaves
# an error code (4xx, 5xx), as Net::Cmd->ok tells.
sub record_client ($self, $class, $methods) {

  # Connecting includes the greeting, and the hello of Net::SMTP. The
  # client knows the host it got connected to.
  $self->patch(
    $class, $class, 'new',
    {
      before => sub ($integration, $context, $package, @args) {
        return $integration->_start(
          $integration->instrumentation($context),
          description => 'connect',
          server      => sub { _connect_data(@args) },
          failed      => sub ($client = undef) { !$client },
          connected   => \&_server_data,
          breadcrumb  => !!1,
        );
      },
      after   => \&_record,
      finally => \&_end,
    }
  );

  for my $name (sort keys $methods->%*) {
    my $method = $methods->{$name};
    $self->patch(
      $class, $class, $name,
      {
        before => sub ($integration, $context, $client, @args) {
          my $instrumentation = $integration->instrumentation($context);
          return $integration->_start(
            $instrumentation,
            description => sub {
              my $describe = $method->{describe} or return $name;
              return $describe->($instrumentation, $name, $client, @args);
            },
            server     => sub { _server_data($client) },
            failed     => sub (@) { !$client->ok },
            breadcrumb => $method->{breadcrumb},
          );
        },
        after   => \&_record,
        finally => \&_end,
      }
    );
  }
  return;
}

# description and server are code, as what they read may fail: the call is
# recorded without. Methods built on others (e.g. Net::FTP's rmdir with
# $recurse) get child spans for them.
sub _start ($self, $instrumentation, %command) {
  my $description = $command{description};
  $description = guarded($description) // $self->protocol if ref $description;
  my $server = guarded($command{server}) // {};
  return {
    %command,
    instrumentation => $instrumentation,
    description     => $description,
    server          => $server,
    span            => $instrumentation->start_active_span(
      { op => $self->op, description => $description, data => $server }
    ),
  };
}

sub _record ($self, $context, $command, $outcome) {
  my ($instrumentation, $span, $server)
    = $command->@{qw(instrumentation span server)};
  my $ok = $outcome->has_returned && !$command->{failed}->($outcome->result);
  $server = { $server->%*, $command->{connected}->($outcome->value)->%* }
    if $ok && $command->{connected};
  $instrumentation->set_attributes($span, $server);
  $span->set_status(Sentry::Internal::SpanStatus->from_failed(!$ok)) if $span;

  $instrumentation->add_breadcrumb({
    category => $self->protocol,
    message  => $command->{description},
    data     => $server,
    $ok ? () : (level => Sentry::Severity::ERROR),
  })
    if $command->{breadcrumb} && $self->breadcrumbs;
  return;
}

sub _end ($self, $context, $command, $outcome) {
  $command->{instrumentation}->end_span($command->{span}, $outcome);
  return;
}

# Host and port as passed to new: ($host, %options) or (Host => ..., ...)
sub _connect_data (@args) {
  my ($host, %options) = @args % 2 ? @args : (undef, @args);
  $host //= $options{Host};
  return {
    defined $host && !ref $host ? ('server.address' => $host) : (),
    ($options{Port} // '') =~ /\A[0-9]+\z/
    ? ('server.port' => 0+ $options{Port})
    : (),
  };
}

# The host as the application named it, and the port connected to
sub _server_data ($client) {
  return {} if !blessed $client || !$client->can('host');
  my ($host, $port) = ($client->host, $client->peerport);
  return {
    defined $host ? ('server.address' => $host)    : (),
    $port         ? ('server.port'    => 0+ $port) : (),
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::NetCmd - Internal: base of the integrations of libnet clients

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The base
class of L<Sentry::Integration::NetFTP> and L<Sentry::Integration::NetSMTP>:
records connecting and the methods of a L<Net::Cmd> client as spans and
breadcrumbs.

=head1 METHODS

=head2 protocol

The category of the breadcrumbs.

=head2 op

The op of the spans, by default C<E<lt>protocolE<gt>.client>.

=head2 record_client

  $self->record_client('Net::FTP', {
    cwd => {
      describe => sub ($instrumentation, $name, $ftp, $dir = '/') {
        "$name $dir";
      },
    },
    quit => { breadcrumb => 1 },
  });

Records C<new> as C<connect> and the given methods, as spans named after
the method (and breadcrumbs with it as message) unless C<describe> says
otherwise.

=cut
