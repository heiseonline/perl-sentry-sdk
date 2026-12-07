package Sentry::Integration::Modules;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Scalar::Util                 qw(blessed);
use Sentry::Internal::Stacktrace ();

# https://develop.sentry.dev/sdk/foundations/client/integrations/modules/
# The modules the process has loaded, from %INC, with their $VERSION.
# Built again only once more are loaded: most events of a process find
# them as the last one did. Those without version are asked again, as a
# module still compiling has none yet; not the SDK's own, which have none.
# Copied per event, as event processors and before_send may change it.
my ($Modules, $Unversioned, $Loaded) = ({}, [], -1);

sub setup_once ($self) {
  $self->activate;
  return;
}

# Errors and messages: feedback is about the application, not its code
# (https://develop.sentry.dev/sdk/foundations/client/integrations/modules/#event-type-filtering)
sub process_event ($self, $event, $hint, $client) {
  return $event if defined $event->{type};
  $event->{modules} = { _modules()->%*, ($event->{modules} // {})->%* };
  return $event;
}

sub _modules () {
  if (keys %INC != $Loaded) {
    $Loaded = keys %INC;
    ($Modules, $Unversioned) = ({}, []);
    for my $file (keys %INC) {

      # Files a require failed for, or loaded by path (scripts, .pl)
      next if !defined $INC{$file};
      my ($path) = $file =~ m{\A(\w+(?:/\w+)*)\.pm\z} or next;
      my $module = $path =~ s{/}{::}gr;

      # The SDK's own modules but Sentry::SDK have no version, and there
      # are more than a hundred
      push $Unversioned->@*, $module
        if !_add_version($module)
        && !Sentry::Internal::Stacktrace->is_sdk_module($file);
    }
  }
  $Unversioned = [grep { !_add_version($_) } $Unversioned->@*];
  return $Modules;
}

sub _add_version ($module) {
  my $version = _version_of($module);
  return !!0 if !defined $version || !length $version;
  $Modules->{$module} = "$version";
  return !!1;
}

# The variable, not ->VERSION, which a class may override to die. Looked up
# in the package, which naming the variable would give one.
sub _version_of ($module) {
  my $glob = do {
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    ${"${module}::"}{VERSION};
  };
  return undef if ref \$glob ne 'GLOB';
  my $version = ${ *{$glob}{SCALAR} };
  return undef
    if ref $version && !(blessed $version && $version->isa('version'));
  return $version;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Modules - The modules loaded, on every event

=head1 DESCRIPTION

A default integration, as the
L<Modules spec|https://develop.sentry.dev/sdk/foundations/client/integrations/modules/>
asks: errors and messages get the modules the process has loaded (from
C<%INC>) and their C<$VERSION> as C<modules>, which Sentry shows with the
event. Modules without version are left out, as are files loaded by path.
The list is built again only once more modules have been loaded; modules
an event has already keep their version. Turn it off with
C<< disabled_integrations => ['Sentry::Integration::Modules'] >>.

=head1 METHODS

=head2 setup_once, process_event

See L<Sentry::Integration::Base>.

=cut
