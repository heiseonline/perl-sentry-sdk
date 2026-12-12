package Sentry::Instrumentation::Db;
use Sentry::Internal::Base 'Sentry::Instrumentation';

use Carp                         qw(croak);
use Hash::Util                   qw(lock_hashref);
use Sentry::Internal::Stacktrace ();

# Its frames sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# A slow query names the code of the application that ran it, which
# Sentry's Queries insight shows (Spec: telemetry/traces/#enabledbquerysource).
# Called before the span finishes, inside the call of the application.
sub add_query_source ($self, $span) {
  return if !$span || !$span->is_recording;
  my $options = $self->context->options;
  return
    if !$options->enable_db_query_source
    || !$span->took_longer_than($options->db_query_source_threshold_ms);

  $self->add_code_source($span,
    Sentry::Internal::Stacktrace->frames_from_caller);
  return;
}

# https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization:
# the name of a span holds no query whose literals were not replaced, as
# server-side scrubbing leaves names alone
sub span_name ($self, $data, $parameterized = undef) {
  return $parameterized if defined $parameterized && length $parameterized;
  return $data->{'db.query.summary'} if defined $data->{'db.query.summary'};

  my ($target)
    = grep { defined && length }
    $data->@{
    qw(db.collection.name db.stored_procedure.name db.namespace server.address)
    };
  my $operation = $data->{'db.operation.name'};
  return "$operation $target" if defined $operation && defined $target;
  return $target // $data->{'db.system.name'};
}

# https://getsentry.github.io/sentry-conventions/attributes/db/ and
# .../server/: the attributes of a database call, by the names span_data
# takes
use constant _SPAN_DATA => lock_hashref({
  system     => 'db.system.name',
  driver     => 'db.driver.name',
  namespace  => 'db.namespace',
  collection => 'db.collection.name',
  operation  => 'db.operation.name',
  user       => 'db.user',
  address    => 'server.address',
  port       => 'server.port',
});

# Integrations know what they know of a call: what is unknown, empty or (a
# port) no number is left out rather than sent as an empty attribute
sub span_data ($class, @fields) {
  my %data;
  while (my ($field, $value) = splice @fields, 0, 2) {
    croak "Unknown span data: $field" if !exists _SPAN_DATA->{$field};
    my $key = _SPAN_DATA->{$field};
    next if !defined $value || ref $value || $value eq '';
    next if $field eq 'port' && $value !~ /\A[0-9]+\z/;
    $data{$key} = $field eq 'port' ? 0+ $value : "$value";
  }
  return \%data;
}

# The query as it is may hold any value of the application; the same
# section allows it in db.query.text, which server-side scrubbing reads.
# Code making the query is called only then. Also returns whether the text
# is the parameterized query, which is never scrubbed:
# https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization-in-the-sdk
sub query_text ($self, $parameterized, $query) {
  return ($parameterized, !!1) if !$self->context->options->send_default_pii;
  return (ref $query eq 'CODE' ? $query->() : $query, !!0);
}

# https://conventions.sentry.dev/attributes/db/#db-query-parameter-key:
# bind values by their 0-based position, as strings. References (arrays of
# PostgreSQL, objects) are left to the normalizer of the attributes, whose
# failures the application never sees.
sub query_parameters ($self, $values) {
  my %parameters;
  for my $position (0 .. $values->$#*) {
    my $value = $values->[$position] // next;
    $parameters{"db.query.parameter.$position"}
      = ref $value ? $value : "$value";
  }
  return \%parameters;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Db - What database integrations record

=head1 SYNOPSIS

  sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

  # In the phases of Sentry::Integration::Base's patch
  before => sub ($integration, $context, $dbh, $sql, @) {
    return $integration->instrumentation($context)->start_span(
      { op => 'db', description => $sql, data => { 'db.query.text' => $sql } });
  },
  finally => sub ($integration, $context, $span, $outcome) {
    my $db = $integration->instrumentation($context);
    $db->add_query_source($span);
    $db->end_span($span, $outcome);
  },

=head1 DESCRIPTION

The
building block of the integrations of databases, a
L<Sentry::Instrumentation>.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 add_query_source

  $db->add_query_source($span);

If the query took longer than
L<Sentry::SDK/"enable_db_query_source, db_query_source_threshold_ms">, adds
the innermost frame of the application's code (see
L<Sentry::SDK/"in_app_include, in_app_exclude">) to the span, as
C<code.file.path>, C<code.line.number> and C<code.function.name> (fully
qualified, e.g. C<My::Repository::find>), the attributes
L<enableDbQuerySource|https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource>
names. Call it from the code ending the span, while the
application's call is still on the stack. Does nothing without span.

=head2 span_data

  my $data = Sentry::Instrumentation::Db->span_data(
    system    => 'postgresql',
    driver    => 'DBD::Pg',
    namespace => $database,
    operation => 'SELECT',
    address   => $host,
    port      => $port,
  );

The attributes of a database call as Sentry's conventions name them, for
the C<data> of a span: C<system> (C<db.system.name>), C<driver>
(C<db.driver.name>), C<namespace> (C<db.namespace>), C<collection>
(C<db.collection.name>), C<operation> (C<db.operation.name>), C<user>
(C<db.user>), C<address> (C<server.address>) and C<port> (C<server.port>,
a number). Undefined and empty values, references and ports that are no
number are left out; unknown names die.

=head2 span_name

  my $name = $db->span_name(\%data, $parameterized_query);

The name of a query's span, following
L<https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization>:
the parameterized query if there is one, else the first of
C<db.query.summary>, C<< <db.operation.name> <target> >>, the target
(C<db.collection.name>, C<db.stored_procedure.name>, C<db.namespace> or
C<server.address>) and C<db.system.name> in C<%data>. Never the query as
the application ran it.

=head2 query_text

  my ($text, $is_parameterized)
    = $db->query_text($parameterized_query, $query);
  my ($text, $is_parameterized)
    = $db->query_text($parameterized_query, sub { make_query() });

The C<db.query.text> of a span: the query as it is with
L<Sentry::SDK/"send_default_pii">, else the parameterized one. C<$query>
may be code returning it, called only with C<send_default_pii>. The
second value tells whether the text is the parameterized query, which
goes into C<parameterized> of the span context and breadcrumb (see
L<Sentry::Instrumentation/"in_span">) rather than into the scrubbed data.

=head2 query_parameters

  my $attributes = $db->query_parameters(\@bind_values);

The bind values of a query as attributes
C<db.query.parameter.E<lt>positionE<gt>>, as strings; undefined values are
left out, references are normalized like other attributes (see
L<Sentry::Instrumentation/"scrubbed_attributes">).

=cut
