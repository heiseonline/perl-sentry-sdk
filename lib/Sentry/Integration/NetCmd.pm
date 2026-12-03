package Sentry::Integration::NetCmd;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util  qw(blessed);
use Sentry::Scope ();

# Its wrappers sit between the application and libnet: croak of the client
# (e.g. on wrong arguments) reports the application's line, as without the
# SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

# The op of the spans and the category of the breadcrumbs, e.g. ftp.client
# and ftp
sub protocol ($self) {
  die ref($self) . ' must implement protocol()';
}

# Records the connection (new) and the given methods of $class, a Net::Cmd
# client: $methods->{$name} = { describe => sub ($name, $client, @args)
# {...}, breadcrumb => $bool }, described by their name without describe. A method fails if it leaves an error code (4xx,
# 5xx), as Net::Cmd->ok tells.
sub record_client ($self, $class, $methods) {

  # Connecting includes the greeting, and the hello of Net::SMTP. The
  # client knows the host it got connected to.
  $self->patch(
    $class, $class, 'new',
    sub ($integration, $orig, $package, @args) {
      return $integration->_in_command_span(
        description => 'connect',
        server      => sub { _connect_data(@args) },
        call        => sub { $orig->($package, @args) },
        failed      => sub ($client = undef) { !$client },
        connected   => \&_server_data,
        breadcrumb  => !!1,
      );
    }
  );

  for my $name (sort keys $methods->%*) {
    my $method = $methods->{$name};
    $self->patch(
      $class, $class, $name,
      sub ($integration, $orig, $client, @args) {
        return $integration->_in_command_span(
          description => sub {
            my $describe = $method->{describe} or return $name;
            return $describe->($name, $client, @args);
          },
          server     => sub { _server_data($client) },
          call       => sub { $orig->($client, @args) },
          failed     => sub (@) { !$client->ok },
          breadcrumb => $method->{breadcrumb},
        );
      }
    );
  }
  return;
}

# description and server are code, as what they read may fail: recording
# must never break the call
sub _in_command_span ($self, %command) {
  my $description = $command{description};
  $description = Sentry::Integration::Base::guarded($description)
    // $self->protocol
    if ref $description;
  my $server = Sentry::Integration::Base::guarded($command{server}) // {};

  my $in_span = sub ($scope = undef) {
    return $self->in_span(
      {
        op          => $self->protocol . '.client',
        description => $description,
        data        => $server,
      },
      sub ($span) {
        $scope->set_span($span) if $scope && $span;
        return $command{call}->();
      },
      sub ($span, $error, @result) {
        my $ok = !defined $error && !$command{failed}->(@result);
        $server = { $server->%*, $command{connected}->($result[0])->%* }
          if $ok && $command{connected};
        if ($span) {
          $span->set_data($_ => $server->{$_}) for keys $server->%*;
          $span->status($ok ? 'ok' : 'internal_error');
        }

        $self->add_breadcrumb({
          category => $self->protocol,
          message  => $description,
          data     => $server,
          $ok ? () : (level => 'error'),
        })
          if $command{breadcrumb} && $self->breadcrumbs;
      }
    );
  };

  # Methods built on others (e.g. Net::FTP's rmdir with $recurse) get child
  # spans for them
  return $self->tracing && Sentry::Scope->get_active_span
    ? Sentry::Scope->with_scope($in_span)
    : $in_span->();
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

Sentry::Integration::NetCmd - Internal: base of the integrations of libnet clients

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The base
class of L<Sentry::Integration::NetFTP> and L<Sentry::Integration::NetSMTP>:
records connecting and the methods of a L<Net::Cmd> client as spans and
breadcrumbs.

=head1 METHODS

=head2 protocol

The op of the spans is C<E<lt>protocolE<gt>.client>, the category of the
breadcrumbs the protocol.

=head2 record_client

  $self->record_client('Net::FTP', {
    cwd  => { describe => sub ($name, $ftp, $dir = '/') {"$name $dir"} },
    quit => { breadcrumb => 1 },
  });

Records C<new> as C<connect> and the given methods, described by their
name unless C<describe> says otherwise.

=cut
