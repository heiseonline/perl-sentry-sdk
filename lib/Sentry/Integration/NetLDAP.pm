package Sentry::Integration::NetLDAP;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();

use Scalar::Util qw(blessed);

# Its wrappers sit between the application and the directory: croak of
# Net::LDAP reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.db.ldap'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

# The operations, with whether their first argument may be the DN
my %OPERATIONS = (
  add       => 1,
  bind      => 1,
  compare   => 1,
  delete    => 1,
  moddn     => 1,
  modify    => 1,
  search    => 0,
  start_tls => 0,
);

# Attributes of RDNs naming the place in the tree rather than an entry,
# shown also without send_default_pii
my %STRUCTURAL = map { ($_ => 1) } qw(c dc l o ou st);

sub install ($self) {
  for my $operation (sort keys %OPERATIONS) {
    $self->patch(
      'Net::LDAP',
      'Net::LDAP',
      $operation,
      sub ($integration, $orig, $ldap, @args) {
        return $integration->_operation($operation, $ldap, \@args,
          sub { $orig->($ldap, @args) });
      }
    );
  }
  return;
}

sub _operation ($self, $operation, $ldap, $args, $code) {
  my $request = guarded(sub { $self->_describe($operation, $ldap, $args) })
    or return $code->();

  # Asynchronous operations return before the server answered
  return $code->() if $ldap->can('async') && $ldap->async;

  # The returned message tells the outcome, also when the application
  # ignores it (void context)
  my $want   = wantarray;
  my @result = $self->instrumentation->in_span(
    $request,
    sub ($span) { $code->() },
    sub ($span, $error, $message = undef, @) {
      _set_result($span, $message) if $span && !defined $error;
      $self->instrumentation->add_query_source($span);
      my %as_is = $request->{parameterized}->%*;
      $self->instrumentation->add_breadcrumb({
        type     => 'query',
        category => 'ldap',
        message  => $request->{data}{'db.query.text'}
          // $as_is{'db.query.text'},
        data          => { $request->{data}->%* },
        parameterized => {
          %as_is ? (message => $as_is{'db.query.text'}) : (),
          data => \%as_is,
        },
      })
        if $self->breadcrumbs;
    }
  );
  return $want ? @result : $result[0];
}

# Failed operations return a message with a result code (they die only on
# programming errors). compare answers with compareFalse (5) or
# compareTrue (6), which are no failure.
use constant { _COMPARE_FALSE => 5, _COMPARE_TRUE => 6 };

sub _set_result ($span, $message) {
  my $code = blessed $message && $message->can('code') ? $message->code : undef;
  return if !defined $code;
  $span->set_status(Sentry::Internal::SpanStatus->from_failed(_failed($code)));
  $span->set_attribute('db.response.status_code'   => "$code");
  $span->set_attribute('db.response.returned_rows' => $message->count)
    if $message->can('count') && $message->isa('Net::LDAP::Search');
  return;
}

sub _failed ($code) {
  return $code && $code != _COMPARE_FALSE && $code != _COMPARE_TRUE;
}

# The operation with the DN it works on and, for searches, the base, scope
# and filter. The values in filters and of the RDNs naming entries (e.g.
# uid=jane) are masked in the name, and in db.query.text without
# send_default_pii. Passwords and the values of entries are never
# recorded.
sub _describe ($self, $operation, $ldap, $args) {
  my %request = _request($operation, $args->@*);
  my $masked  = _text(\%request, 1);
  my ($query, $parameterized)
    = $self->instrumentation->query_text($masked, sub { _text(\%request, 0) });
  my %query = ('db.query.text' => $query);

  my ($host, $port) = map { $ldap->can($_) ? $ldap->$_ : undef } qw(host port);
  return {
    op          => 'db.ldap',
    description => $masked,
    data        => {
      'db.system.name'    => 'ldap',
      'db.operation.name' => $operation,
      $parameterized ? ()                          : %query,
      defined $host  ? ('server.address' => $host) : (),
      defined $port
        && $port =~ /\A[0-9]+\z/ ? ('server.port' => 0+ $port) : (),
    },
    parameterized => $parameterized ? \%query : {},
  };
}

# The operation, the DN it works on and, of searches, scope and filter
sub _request ($operation, @args) {
  my $dn = $OPERATIONS{$operation} && @args % 2 ? shift @args : undef;
  my %options;
  while (my ($name, $value) = splice @args, 0, 2) {
    $options{ $name =~ s/\A-//r } = $value;
  }
  $dn //= $options{dn} // $options{base};
  $dn = $dn->dn if blessed $dn && $dn->can('dn');
  my $search = $operation eq 'search';
  my $filter = $search ? $options{filter} : undef;
  $filter = $filter->as_string if blessed $filter && $filter->can('as_string');
  return (
    operation => $operation,
    dn        => $dn,
    scope     => $search ? $options{scope} : undef,
    filter    => $filter,
  );
}

sub _text ($request, $masked) {
  my ($operation, $dn, $scope, $filter)
    = $request->@{qw(operation dn scope filter)};
  my @parts = ($operation);
  push @parts, $masked ? _masked_dn("$dn") : "$dn" if defined $dn && length $dn;
  push @parts, "scope=$scope"                      if defined $scope;
  push @parts, $masked ? _masked_filter("$filter") : "$filter"
    if defined $filter;
  return join ' ', @parts;
}

# RDNs are separated by unescaped commas, their attributes by plus signs
sub _masked_dn ($dn) {
  return join ',', map { _masked_rdn($_) } split /(?<!\\),/, $dn;
}

sub _masked_rdn ($rdn) {
  return join '+', map { _masked_attribute($_) } split /(?<!\\)\+/, $rdn;
}

sub _masked_attribute ($attribute) {
  my ($type) = $attribute =~ /\A\s*([^=]+?)\s*=/;
  return defined $type && !$STRUCTURAL{ lc $type } ? "$type=*" : $attribute;
}

# Values are escaped (\29 or \) for a parenthesis): what is between an
# operator and the closing parenthesis is the value. Presence (=*) stays.
# Net::LDAP takes filters without the outer parentheses as well. What does
# not parse that way is masked as a whole.
sub _masked_filter ($filter) {
  $filter = "($filter)" if $filter !~ /\A\s*\(/;
  my $masked = $filter =~ s{
    \( ([^()=~<>]+?) (~=|>=|<=|=) ((?:\\.|[^()\\])*) \)
  }{ "($1$2" . ($2 eq '=' && $3 eq '*' ? '*' : '?') . ')' }gerx;
  return $masked =~ /=(?![?*]\))/ ? '?' : $masked;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::NetLDAP - Spans and breadcrumbs for Net::LDAP operations

=head1 DESCRIPTION

Enabled by default. Records the operations C<bind>, C<search>, C<add>,
C<modify>, C<delete>, C<moddn>, C<compare> and C<start_tls> of L<Net::LDAP>
as spans (op C<db.ldap>) and breadcrumbs (category C<ldap>). The span is
named after the operation with the DN it works on, and for searches the
base, the scope and the filter, e.g.
C<search ou=people,dc=example,dc=com scope=one (uid=?)>.

Passwords and the attribute values of entries are never recorded. In the
name, the values in filters become C<?> (presence tests like C<(mail=*)>
stay) and the values of RDNs naming an entry become C<*>
(C<uid=*,ou=people,dc=example,dc=com>); those of C<dc>, C<ou>, C<o>,
C<c>, C<l> and C<st> stay, as they name the place in the tree. Span names
are not scrubbed on the server (see
L<https://develop.sentry.dev/sdk/foundations/data-scrubbing/#fields-without-server-side-scrubbing>).
The attribute C<db.query.text> and the breadcrumb are the same text, with
L<Sentry::SDK/"send_default_pii"> with the values.

Spans carry the attributes C<db.system.name> (C<ldap>), C<db.operation.name>, C<db.query.text>, C<server.address>,
C<server.port>, the result code as C<db.response.status_code> and, for
searches, the number of entries as C<db.response.returned_rows>. Failed
operations (a result code other than success, compareFalse and
compareTrue) get the status C<error>, the others C<ok>.

Operations of connections in asynchronous mode (C<async =E<gt> 1>) are not
recorded, as they return before the server answered.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.ldap> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
