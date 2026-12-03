package Sentry::Integration::DBIxClass;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util             qw(blessed);
use Sentry::Integration::DBI ();

# The statements of DBIx::Class are recorded by the DBI integration; this
# one names the result source (table and class) they belong to, which the
# generated SQL of joins and prefetches hardly shows

sub origin ($self) {'auto.db.dbix_class'}

# Every statement of the storage passes _execute (select, insert, update,
# delete) or _insert_bulk (populate); their first argument after the
# operation names the result source
my %SOURCE_INDEX = (_execute => 1, _insert_bulk => 0);

sub install ($self) {
  for my $method (sort keys %SOURCE_INDEX) {
    $self->patch(
      'DBIx::Class::Storage::DBI',
      'DBIx::Class::Storage::DBI',
      $method,
      sub ($integration, $orig, $storage, @args) {
        ## no critic (Variables::ProhibitLocalVars, Variables::ProhibitPackageVars)
        local $Sentry::Integration::DBI::Context
          = Sentry::Integration::Base::guarded(
            sub { $integration->_context($args[$SOURCE_INDEX{$method}]) });
        ## use critic
        return $orig->($storage, @args);
      }
    );
  }
  return;
}

sub _context ($self, $ident) {
  my $source = _source($ident) or return undef;
  my $table  = $source->name;
  return {
    origin => $self->origin,
    data   => {
      'db.dbix_class.source' => $source->source_name,
      defined $table && !ref $table ? ('db.collection.name' => $table) : (),
    },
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

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DBIxClass - Result sources for the spans of DBIx::Class statements

=head1 DESCRIPTION

Enabled by default, active once L<DBIx::Class> runs a statement. The
statements themselves are recorded by L<Sentry::Integration::DBI> (without
it, there are no spans); this integration adds to their spans what the
generated SQL hardly shows: the result source a statement belongs to, as
C<db.dbix_class.source> (e.g. C<User>) and its table as
C<db.collection.name>, and the origin C<auto.db.dbix_class>. Selects with
joins or prefetches name the source of the result set. Statements DBI
runs on behalf of such a statement (e.g. fetching an inserted id, or those
of C<on_connect_do> when it connects) are attributed to its source as well.

It relies on internals of L<DBIx::Class::Storage::DBI> (C<_execute> and
C<_insert_bulk>); if a release lacks them, it warns and disables itself.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of DBIx::Class statements have the origin C<auto.db.dbix_class>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
