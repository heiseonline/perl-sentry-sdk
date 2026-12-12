package Sentry::LogEntry;
use Sentry::Internal::Base -base;

use List::Util            qw(any);
use Sentry::Internal::Try qw(try_catch);

# https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/
# Sentry groups message events by the template, not the formatted text,
# which differs with every id or name in it.

has template   => (default => '');
has parameters => (is      => 'lazy', default => sub { [] });

# A copy: the caller may reuse its list until the event is sent. The
# template as text, also if it is digits perl holds as number.
sub new ($class, %args) {
  my $template = $args{template};
  return $class->SUPER::new(
    %args,
    parameters => [($args{parameters} // [])->@*],
    defined $template && !ref $template ? (template => "$template") : (),
  );
}

# A template that does not match its parameters, or parameters that are no
# numbers for %d, are no reason to warn in the application's log, nor to
# lose the message: the parameters are sent, too. sprintf on copies: on
# Perls before 5.36, a number formatted as string would be sent as string.
sub formatted ($self) {
  my $template = $self->template // '';
  return $template if !_is_bounded($template);
  my @parameters = $self->parameters->@*;
  return try_catch(
    sub {
      no warnings;    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      sprintf $template, @parameters;
    },
    sub ($) {$template}
  );
}

# sprintf allocates what widths and precisions ask for (%2000000000s), also
# those taken from parameters (%*s), and a vector directive's (%v9d) per
# character of its parameter: templates asking for more than this, for
# parameters' widths or for vectors of a width are not formatted
use constant _MAX_FIELD => 1024;

# A directive: parameter index, flags, vector flag, width and precision.
# ASCII digits: sprintf takes no others.
use constant _DIRECTIVE => qr{
  %(?: % | (?:\d+\$)? [-+\ 0\#]* (\*(?:\d+\$)?)? (v?) ([*\d]*) (?:\.([*\d]*))? )
}xa;

sub _is_bounded ($template) {
  while ($template =~ /@{[_DIRECTIVE]}/g) {
    my ($join, $vector, $width, $precision) = ($1, $2, $3, $4);
    next if !defined $vector;    # %%
    my @sizes = grep { defined && length } $width, $precision;
    return !!0 if defined $join || ($vector && @sizes);
    return !!0 if any { index($_, '*') >= 0 || $_ > _MAX_FIELD } @sizes;
  }
  return !!1;
}

sub to_payload ($self) {
  return {
    message   => $self->template,
    params    => [$self->parameters->@*],
    formatted => $self->formatted,
  };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::LogEntry - A message template and its parameters

=head1 SYNOPSIS

  my $entry = Sentry::LogEntry->new(
    template   => 'Cart %s has %d items',
    parameters => [$cart_id, 3],
  );
  $entry->formatted;    # "Cart 6f1c has 3 items"

=head1 DESCRIPTION

The message of an event as template and parameters, Sentry's
L<logentry|https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/>.
Sentry groups message events by the template, so that messages differing
only in their parameters (ids, names, paths) make one issue.
L<Sentry::SDK/"capture_message"> sends one when given parameters, and
L<Sentry::Logs> formats its templates with it.

=head1 ATTRIBUTES

=head2 template

The message with C<sprintf> placeholders (C<%s>, C<%d> ...).

=head2 parameters

The values of the placeholders, a copy of the list given to L</new>.

=head1 METHODS

=head2 new

  my $entry = Sentry::LogEntry->new(template => $template,
    parameters => \@parameters);

=head2 formatted

The template formatted by C<sprintf>. A template that does not match its
parameters gives no warning; one C<sprintf> cannot format (e.g. a width
too large) is returned as it is.

=head2 to_payload

The C<logentry> of an event: the template as C<message>, the parameters as
C<params> and the C<formatted> text.

=cut
