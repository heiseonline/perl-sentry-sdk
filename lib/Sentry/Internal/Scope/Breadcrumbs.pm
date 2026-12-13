package Sentry::Internal::Scope::Breadcrumbs;
use Sentry::Internal::Base -base;

use Hash::Util::FieldHash    qw(fieldhash);
use Scalar::Util             qw(refaddr);
use Sentry::Internal::Clock  ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);
use Sentry::Internal::Value  qw(is_finite_number);

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/

# The breadcrumbs of a scope: a buffer of at most max_breadcrumbs, filled
# by add only, so that each passes before_breadcrumb.

# When each breadcrumb was added, across the scopes: they are merged in
# that order, never by timestamp, as the spec says. Keyed by the
# breadcrumb, which copies of a buffer share; gone with it.
fieldhash my %Added;
my $Added = 0;

# Oldest first
has _items => (is => 'lazy', default => sub { [] });

# Breadcrumbs of other scopes that clear hid from the events of this one,
# by address. Holding them keeps the address from being reused by a new
# breadcrumb.
has _hidden => (is => 'lazy', default => sub { {} });

# Breadcrumbs added directly to a scope (e.g. in configure_scope) get the
# same treatment as those of Sentry::SDK->add_breadcrumb: before_breadcrumb
# may have to scrub personal data. The oldest go once there are more than
# max_breadcrumbs. $options: those of the client adding it.
sub add ($self, $breadcrumb, $hint, $options) {
  $breadcrumb
    = { timestamp => Sentry::Internal::Clock::now(), $breadcrumb->%* };

  # Seconds read from text as number: the JSON codecs would write a string
  my $timestamp = $breadcrumb->{timestamp};
  $breadcrumb->{timestamp} = 0+ $timestamp if is_finite_number($timestamp);

  if (my $before_breadcrumb = $options->before_breadcrumb) {
    $breadcrumb = try_catch(
      sub { $before_breadcrumb->($breadcrumb, $hint // {}) },
      sub ($error) {
        logger->error(
          "before_breadcrumb failed, dropping the breadcrumb: $error");
        return undef;
      }
    );
    return $self if !$breadcrumb;
  }

  my $items = $self->{_items} //= [];
  push $items->@*, $breadcrumb;
  $Added{$breadcrumb} = ++$Added;
  _keep_last($items, $options->max_breadcrumbs);
  return $self;
}

# A copy, oldest first
sub items ($self) {
  return [$self->_items->@*];
}

sub is_empty ($self) {
  return !$self->_items->@*;
}

# Empties the buffer, and hides the breadcrumbs of the other buffers given
# (those of the scopes below) from the events of its scope. Breadcrumbs
# added to them later show up.
sub clear ($self, @others) {
  $self->_items->@* = ();
  $self->_hidden->%*
    = map { (refaddr $_ => $_) } map { $_->_items->@* } @others;
  return $self;
}

# Copies of the lists, not of the breadcrumbs
sub clone ($self) {
  return
    ref($self)
    ->new(_items => [$self->_items->@*], _hidden => { $self->_hidden->%* },);
}

# Those of the buffers of the scopes in effect, in the order they were
# added, without those hidden, the last $max of them
sub merged ($class, $buffers, $max) {
  my %hidden = map { $_->_hidden->%* } $buffers->@*;
  my @items
    = map { $_->[1] }
    sort  { $a->[0] <=> $b->[0] }
    grep  { !$hidden{ refaddr $_->[1] } }
    map   { [$Added{$_} // 0, $_] } map { $_->_items->@* } $buffers->@*;
  _keep_last(\@items, $max);
  return $class->new(_items => \@items);
}

sub _keep_last ($items, $max) {
  splice $items->@*, 0, $items->@* - $max if $items->@* > $max;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::Breadcrumbs - Internal: the breadcrumbs of a scope

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
breadcrumb buffer of a L<Sentry::Scope>: bounded by C<max_breadcrumbs>,
filled through C<before_breadcrumb>, merged with those of the other
scopes in effect in the order the breadcrumbs were added.

=head1 METHODS

=head2 add

  $breadcrumbs->add($breadcrumb, $hint, $options);

Adds a breadcrumb as the options of the client say: after
C<before_breadcrumb>, at most C<max_breadcrumbs>.

=head2 items

A copy of the list, oldest first.

=head2 is_empty

=head2 clear

  $breadcrumbs->clear(@buffers_of_the_scopes_below);

Empties the buffer and hides the breadcrumbs the given buffers hold now
from the events of its scope, see L<Sentry::Scope/"clear_breadcrumbs">.

=head2 clone

=head2 merged

  my $merged = Sentry::Internal::Scope::Breadcrumbs->merged(\@buffers, $max);

The breadcrumbs of the buffers in the order they were added, the last
C<$max> of them, without those hidden.

=cut
