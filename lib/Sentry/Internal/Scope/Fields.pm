package Sentry::Internal::Scope::Fields;
use Sentry::Internal::Base;

use List::Util                           qw(first);
use Scalar::Util                         qw(refaddr);
use Sentry::FeatureFlags                 ();
use Sentry::Internal::Scope::Attributes  ();
use Sentry::Internal::Scope::Breadcrumbs ();

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/

# The attributes of a scope, and how a clone, the scope events are
# captured with (see merged) and clear treat each of them. One table keeps
# a new attribute from being forgotten in one of these places.
#
# clone: hash or list (a copy of the container, not of its content), clone
#   (the value's clone method), share (the value itself), none (left out)
# merge: combine (the hashes of all scopes, later ones win), concat (the
#   lists of all scopes), last (the last defined value), none (left out),
#   or a code ref. Each is called with the name and the merge context:
#   the scopes (global, isolation, current; each once), the client and its
#   options, and the isolation scope.
# clear: whether clear removes it, or the name of a method doing it
my %FIELDS = (
  attachments =>
    { default => sub { [] }, clone => 'list', merge => 'concat', clear => 1, },

  # Of logs, metrics and spans: a Sentry::Internal::Scope::Attributes
  attributes => {
    default => sub { Sentry::Internal::Scope::Attributes->new },
    clone   => 'clone',
    merge   => sub ($, $context) {
      Sentry::Internal::Scope::Attributes->merged(map { $_->attributes }
          $context->{scopes}->@*);
    },
    clear => 1,
  },
  breadcrumbs => {
    default => sub { [] },
    clone   => 'list',
    merge   => sub ($, $context) {
      Sentry::Internal::Scope::Breadcrumbs::merged($context->{scopes},
        $context->{options}{max_breadcrumbs});
    },
    clear => 'clear_breadcrumbs',
  },
  client => {
    clone => 'share',
    merge => sub ($, $context) { $context->{client} },
    clear => 0,
  },
  contexts =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  error_event_processors => {
    default => sub { [] },
    clone   => 'list',
    merge   => 'concat',
    clear   => 0,            # set up by integrations, not by the application
  },
  event_processors =>
    { default => sub { [] }, clone => 'list', merge => 'concat', clear => 0, },
  extra =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  feature_flags => {
    default => sub { Sentry::FeatureFlags->new },
    clone   => 'clone',
    merge   => sub ($, $context) {
      Sentry::FeatureFlags->merged(map { $_->feature_flags }
          $context->{scopes}->@*);
    },
    clear => 1,
  },
  fingerprint => {
    default => sub { [] },
    clone   => 'list',
    merge   => sub ($, $context) {
      (first { $_->@* }
          reverse map { $_->fingerprint } $context->{scopes}->@*) // [];
    },
    clear => 1,
  },
  last_event_id => { clone => 'share', merge => 'none', clear => 0 },
  level         => { clone => 'share', merge => 'last', clear => 1 },

  # The trace of the unit of work: the isolation scope's, see
  # Sentry::Internal::Scope::Trace
  propagation_context => {
    clone => 'share',
    merge => sub ($, $context) {
      $context->{isolation_scope}->propagation_context;
    },
    clear => 1,
  },

  # The request being served (see Sentry::Instrumentation::Web::Request),
  # set on the isolation scope by the web integrations. Events get its
  # request data.
  request => { clone => 'share', merge => 'last', clear => 0 },

  # Data of integrations and plugins for their unit of work, by package,
  # e.g. the callbacks CGI::Application::Plugin::Sentry gets per request.
  # Not part of events.
  integration_data =>
    { default => sub { {} }, clone => 'hash', merge => 'none', clear => 0, },

# The release health session (Sentry::Internal::ReleaseHealth::Session) the errors of
# this scope count for, set on the isolation scope: of the program or the
# request
  session => { clone => 'share', merge => 'last', clear => 0 },

  span => { clone => 'share', merge => 'last', clear => 1 },
  tags =>
    { default => sub { {} }, clone => 'hash', merge => 'combine', clear => 1, },
  transaction_name => { clone => 'share', merge => 'last', clear => 1 },

  # How transaction_name was made (see Sentry::Scope->set_transaction_name),
  # also while the root span is not recorded
  transaction_source => { clone => 'share', merge => 'last', clear => 1 },
  user               => { clone => 'hash',  merge => 'last', clear => 1 },

  # Breadcrumbs of the global and isolation scope that clear_breadcrumbs
  # hid from the events of this scope, by address. Holding them keeps the
  # address from being reused by a new breadcrumb.
  hidden_breadcrumbs => {
    default => sub { {} },
    clone   => 'hash',
    merge   => 'none',
    clear   => 0,            # by clear_breadcrumbs
  },

  # Of isolation scopes: the unit of work they belong to, a token that
  # with_isolation_scope and the start of a request give them. Shared by
  # clones, e.g. the threads of Coro working for one request; the
  # process's isolation scope has none, unless it serves a request (CGI).
  unit_of_work => { clone => 'share', merge => 'none', clear => 0 },

  # Set on the isolation scope of the process (outside of units of work):
  # the process its trace belongs to (see Sentry::Internal::Process->id).
  # Clones have traces of their own.
  trace_owner => { clone => 'none', merge => 'none', clear => 0 },
);

my %CLONE = (
  hash  => sub ($value) { $value && { $value->%* } },
  list  => sub ($value) { [$value->@*] },
  clone => sub ($value) { $value->clone },
  share => sub ($value) {$value},
);

my %MERGE = (
  combine => sub ($name, $context) {
    +{ map { $_->$name->%* } $context->{scopes}->@* };
  },
  concat => sub ($name, $context) {
    [map { $_->$name->@* } $context->{scopes}->@*];
  },
  last => sub ($name, $context) {
    first {defined} reverse map { $_->$name } $context->{scopes}->@*;
  },
);

# What cloned copies, and how: name, copy, whether it has a default
my @CLONED
  = map { [$_, $CLONE{ $FIELDS{$_}{clone} }, defined $FIELDS{$_}{default}] }
  grep { $FIELDS{$_}{clone} ne 'none' } sort keys %FIELDS;

# A misspelt kind would leave the attribute out of clones, or fail only at
# the first event
for my $name (sort keys %FIELDS) {
  my ($clone, $merge) = $FIELDS{$name}->@{qw(clone merge)};
  die "Scope attribute $name: unknown clone $clone\n"
    if $clone ne 'none' && !$CLONE{$clone};
  die "Scope attribute $name: unknown merge $merge\n"
    if !ref $merge && $merge ne 'none' && !$MERGE{$merge};
}

# Name and default of each attribute, for `has`
# Writable: the scope's methods set them. Containers are made when first
# read, see cloned.
sub declarations () {
  return map { ($_ => _declaration($FIELDS{$_}{default})) } sort keys %FIELDS;
}

sub _declaration ($default) {
  return { is => 'rw', defined $default ? (default => $default) : () };
}

# Those events are captured with
sub merged_names () {
  return grep { $FIELDS{$_}{merge} ne 'none' } sort keys %FIELDS;
}

# Copies of the containers, not of their content. A deep copy would also
# copy the span and the client, with its transport and user agent, on
# every clone. Every request clones scopes: containers still unset (their
# default is a new empty one) stay unset rather than being made and copied.
sub cloned ($scope) {
  my %values;
  for my $cloned (@CLONED) {
    my ($name, $copy, $has_default) = $cloned->@*;
    next if $has_default && !exists $scope->{$name};
    $values{$name} = $copy->($scope->$name);
  }
  return %values;
}

# The values of the scopes (global, isolation, current: in this order of
# precedence) combined, by name
sub merged ($scopes, $client, $isolation, @names) {
  my %context = (
    scopes          => [_uniq_by_address($scopes->@*)],
    client          => $client,
    options         => $client->get_options,
    isolation_scope => $isolation,
  );
  return map { ($_ => _merger($_)->($_, \%context)) } @names;
}

sub clear ($scope) {
  for my $name (sort keys %FIELDS) {
    my $clear = $FIELDS{$name}{clear};
    if ($clear =~ /\D/) {
      $scope->$clear;
    } elsif ($clear) {
      delete $scope->{$name};
    }
  }
  return;
}

sub _merger ($name) {
  my $merge = $FIELDS{$name}{merge};
  return ref $merge ? $merge : $MERGE{$merge};
}

sub _uniq_by_address (@scopes) {
  my %seen;
  return grep { !$seen{ refaddr $_ }++ } @scopes;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::Fields - Internal: the attributes of a scope

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The data
a L<Sentry::Scope> holds, and for each attribute how a clone copies it,
how the scopes in effect are combined for an event, and whether
L<Sentry::Scope/"clear"> removes it.

=head1 FUNCTIONS

=head2 declarations

Pairs of attribute name and declaration, for C<has>.

=head2 merged_names

The attributes events are captured with.

=head2 cloned

  my $clone = Sentry::Scope->new(Sentry::Internal::Scope::Fields::cloned($scope));

The attributes of a clone of a scope.

=head2 merged

  my %values = Sentry::Internal::Scope::Fields::merged(
    [$global, $isolation, $current], $client, $isolation, @names);

The named attributes of the scopes combined, later scopes taking
precedence.

=head2 clear

Removes what L<Sentry::Scope/"clear"> removes.

=cut
