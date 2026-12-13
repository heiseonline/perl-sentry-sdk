package Sentry::Integration::DBIxClass;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Scalar::Util                     qw(blessed);
use Sentry::Instrumentation::Db      ();
use Sentry::Instrumentation::Patcher ();
use Sentry::Integration::DBI         ();
use Sub::Util                        qw(subname);

# The statements of DBIx::Class are recorded by the DBI integration; this
# one names the table of the result source they belong to, which the
# generated SQL of joins and prefetches hardly shows, and records its
# transactions

sub origin ($self) {'auto.db.dbix_class'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

# Every statement of the storage passes _execute (select, insert, update,
# delete) or _insert_bulk (populate); their first argument after the
# operation names the result source
my %SOURCE_INDEX = (_execute => 1, _insert_bulk => 0);

# Savepoints of nested transactions (auto_savepoint), which some storages
# (e.g. that of DBD::Pg) set through methods of the driver rather than SQL;
# and the savepoint a call without a name means
my %SAVEPOINT_METHODS = (
  svp_begin   => { operation => 'SAVEPOINT', name => \&_next_savepoint_name, },
  svp_release => {
    operation => 'RELEASE SAVEPOINT',
    name      => sub ($storage) { $storage->savepoints->[-1] },
  },
  svp_rollback => {
    operation => 'ROLLBACK TO SAVEPOINT',
    name      => sub ($storage) { $storage->savepoints->[-1] },
  },
);

sub install ($self) {
  for my $method (sort keys %SOURCE_INDEX) {
    $self->patch(
      'DBIx::Class::Storage::DBI',
      'DBIx::Class::Storage::DBI',
      $method,
      {
        before => sub ($integration, $context, $storage, @args) {
          return Sentry::Integration::DBI->local_statement_context(
            $integration->_span_context_of($args[$SOURCE_INDEX{$method}]));
        },
      }
    );
  }

  # Lexically scoped, unlike txn_begin and txn_scope_guard: a span the
  # statements of the transaction, its BEGIN and COMMIT or ROLLBACK belong to
  $self->patch(
    'DBIx::Class::Storage',
    'DBIx::Class::Storage',
    'txn_do',
    {
      before => sub ($integration, $context, $storage, $code = undef, @) {
        my $dbh = _connected_dbh($storage);
        my $db  = $integration->instrumentation($context);
        return {
          db   => $db,
          span => $db->start_active_span({
            op          => 'db.sql.transaction',
            description => _code_name($code) // 'txn_do',
            data        =>
              { $dbh ? Sentry::Integration::DBI->handle_data($dbh) : () },
          }),
        };
      },
      finally => sub ($integration, $context, $state, $outcome) {
        $state->{db}->end_span($state->{span}, $outcome);
      },
    }
  );

  # Recorded like the statements, by the DBI integration
  for my $method (sort keys %SAVEPOINT_METHODS) {
    $self->patch(
      'DBIx::Class::Storage',
      'DBIx::Class::Storage',
      $method,
      {
        before => sub ($integration, $context, $storage, $name = undef, @) {
          my $dbi = $context->integration('Sentry::Integration::DBI');
          my $dbh = _connected_dbh($storage);
          return if !$dbi || !$dbh;

          my $operation = $SAVEPOINT_METHODS{$method}{operation};
          $name //= $SAVEPOINT_METHODS{$method}{name}->($storage);
          my $origin = Sentry::Integration::DBI->local_statement_context(
            { origin => $integration->origin });
          my $recorded
            = $dbi->start_operation($context, $dbh, $operation,
              defined $name ? "$operation $name" : $operation)
            or return;
          return { dbi => $dbi, recorded => $recorded, origin => $origin };
        },
        after => sub ($integration, $context, $state, $outcome) {
          $state->{dbi}
            ->operation_done($context, $state->{recorded}, $outcome);
        },
        finally => sub ($integration, $context, $state, $outcome) {
          $state->{dbi}
            ->end_operation($context, $state->{recorded}, $outcome);
        },
      }
    );
  }
  return;
}

# DBIx::Class has no public API for these two: dbh connects (or pings)
# when there is no connection, which must stay DBIx::Class's own decision
# (txn_do retries a lost one), and the savepoint name of svp_begin without
# name is made inside it. compatibility checks the latter; storages other
# than DBI's may lack _dbh.
sub _connected_dbh ($storage) {
  return $storage->can('_dbh') ? $storage->_dbh : undef;
}

sub _next_savepoint_name ($storage) {
  return $storage->_svp_generate_name;
}

# Named code (e.g. txn_do(\&save_order)) tells transactions apart
sub _code_name ($code) {
  return undef if ref $code ne 'CODE';
  my $name = Sentry::Instrumentation::Patcher::wrapped_method($code)
    // subname($code);
  return $name =~ /::__ANON__\z/ ? undef : $name;
}

sub compatibility ($self, $module) {
  return Sentry::Integration::Base::COMPATIBLE
    if $module ne 'DBIx::Class::Storage';
  return Sentry::Integration::Base::requires_api(
    map { ['DBIx::Class::Storage', $_] } qw(_svp_generate_name savepoints));
}

sub _span_context_of ($self, $ident) {
  my $source = _source($ident) or return undef;
  my $table  = $source->name;
  return {
    origin => $self->origin,
    data   => Sentry::Instrumentation::Db->span_data(collection => $table),
  };
}

# A result source, or what selects name: the joined sources, the first of
# which is that of the result set
sub _source ($ident) {
  return $ident if blessed $ident && $ident->can('source_name');
  return undef  if ref $ident ne 'ARRAY';

  my $first = $ident->[0];
  $first = $first->[0] if ref $first eq 'ARRAY';
  my $source = ref $first eq 'HASH' && $first->{-rsrc};
  return blessed $source && $source->can('source_name') ? $source : undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DBIxClass - Result sources and transactions of DBIx::Class

=head1 DESCRIPTION

Enabled by default, active once L<DBIx::Class> runs a statement. The
statements themselves are recorded by L<Sentry::Integration::DBI> (without
it, there are no spans); this integration adds to their spans what the
generated SQL hardly shows: the table of the result source a statement
belongs to, as C<db.collection.name>, and the origin
C<auto.db.dbix_class>. Selects with joins or prefetches name the table of
the result set's source. Statements DBI
runs on behalf of such a statement (e.g. fetching an inserted id, or those
of C<on_connect_do> when it connects) are attributed to its source as well.

Database transactions: C<txn_do> is a span (op C<db.sql.transaction>,
named after the code if it is a named sub, else C<txn_do>, with the
attributes of the connection) around the spans of the database
transaction: its C<BEGIN>,
statements and C<COMMIT> or C<ROLLBACK> (see
L<Sentry::Integration::DBI/"Transactions">), nested transactions and
their savepoints. If the code dies, the span gets the status
C<error>; the exception stays the application's, no event is
sent for it, and its return value and context are unchanged.

  $schema->txn_do(\&My::App::Orders::import, $schema, $file);
  # span "My::App::Orders::import" (op db.sql.transaction) with the
  # children BEGIN, the statements, COMMIT

C<txn_begin> and C<txn_scope_guard> have no code a span could enclose
(a guard ends wherever it goes out of scope): they show the C<BEGIN> and
C<COMMIT> or C<ROLLBACK> spans only. Savepoints of nested transactions
(C<auto_savepoint>) and of C<svp_begin>, C<svp_release> and
C<svp_rollback> are spans like C<SAVEPOINT savepoint_0>,
C<RELEASE SAVEPOINT savepoint_0> and
C<ROLLBACK TO SAVEPOINT savepoint_0> (op C<db>, with
C<db.operation.name>), also where the storage sets them through the driver
rather than SQL (L<DBD::Pg>).

Exceptions DBIx::Class throws name the application's code that called it,
as without the SDK, not the SDK's wrappers. Those standing for an error of
DBI are reported with its SQLSTATE or error code, e.g.
C<DBIx::Class::Exception[23505]> (see
L<Sentry::Integration::DBI/"Error types">).

It relies on internals of L<DBIx::Class::Storage::DBI> (C<_execute> and
C<_insert_bulk>) and L<DBIx::Class::Storage> (C<_svp_generate_name>); if
a release lacks them, it warns and disables itself.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of DBIx::Class statements have the origin C<auto.db.dbix_class>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
