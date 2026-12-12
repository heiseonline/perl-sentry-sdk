package Sentry::Integration::LibXSLT;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed);
use Sentry::Internal::Integration::TemplateFrames
  qw(INLINE_TEMPLATE RENDER_OP UNKNOWN_TEMPLATE);

# Its wrappers sit between the application and XML::LibXSLT: croak reports
# the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.template.libxslt'}

# The name of each stylesheet, which the compiled one does not know. Field
# hashes forget an entry when its stylesheet is gone, also in threads.
fieldhash my %Name_of;

sub install ($self) {
  for my $method (qw(parse_stylesheet parse_stylesheet_file)) {
    $self->patch(
      'XML::LibXSLT',
      'XML::LibXSLT',
      $method,
      {
        before => sub ($integration, $context, $xslt, $source = undef, @) {
          my $instrumentation = $integration->instrumentation($context);
          return _start_stylesheet($instrumentation, 'template.parse',
            _name_of_source($instrumentation, $source));
        },
        after => sub ($integration, $context, $state, $outcome) {
          my $stylesheet = $outcome->value;
          $Name_of{$stylesheet} = $state->{name}
            if $outcome->has_returned && ref $stylesheet;
        },
        finally => \&_end_stylesheet,
      }
    );
  }

  # transform_into_chars calls transform
  for my $method (qw(transform transform_file)) {
    $self->patch(
      'XML::LibXSLT',
      'XML::LibXSLT::StylesheetWrapper',
      $method,
      {
        before => sub ($integration, $context, $stylesheet, @) {
          return _start_stylesheet(
            $integration->instrumentation($context),
            RENDER_OP,
            (ref $stylesheet ? $Name_of{$stylesheet} : undef)
              // UNKNOWN_TEMPLATE
          );
        },
        finally => \&_end_stylesheet,
      }
    );
  }

  return;
}

# Spans and errors of code called while transforming (e.g. functions
# registered with register_function) belong to the stylesheet's span
sub _start_stylesheet ($instrumentation, $op, $name) {
  return {
    instrumentation => $instrumentation,
    name            => $name,
    span            =>
      $instrumentation->start_active_span({ op => $op, description => $name }),
  };
}

sub _end_stylesheet ($integration, $context, $state, $outcome) {
  $state->{instrumentation}->end_span($state->{span}, $outcome);
  return;
}

# A file name, or a document, whose URI is its location; libxml2 makes up
# "unknown-<address>" for documents parsed from text
sub _name_of_source ($instrumentation, $source) {
  return UNKNOWN_TEMPLATE if !defined $source;
  return $source          if !ref $source;
  return UNKNOWN_TEMPLATE if !blessed $source || !$source->can('URI');

  my $uri = $source->URI;
  return INLINE_TEMPLATE if !defined $uri || $uri =~ /\Aunknown-[0-9a-f]+\z/;

  # A location may be a URL with credentials
  return $uri =~ m{\A[A-Za-z][A-Za-z0-9+.-]*://}
    ? $instrumentation->scrubber->url($uri)
    : $uri;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::LibXSLT - Spans for XML::LibXSLT

=head1 DESCRIPTION

Enabled by default. Records XSLT with L<XML::LibXSLT> as spans named after
the stylesheet: its file name or the location of its document (C<URI>),
C<< <inline> >> for one parsed from text, C<< <unknown> >> for one
compiled before the integration was installed. Documents and parameters
are never recorded.

=over

=item * C<template.parse>: C<parse_stylesheet> and
C<parse_stylesheet_file>, which compile the stylesheet (and what it imports
or includes).

=item * C<template.render>: C<transform>, C<transform_file> and
C<transform_into_chars> of the compiled stylesheet. Like a template, a
stylesheet renders its output from data, so its spans are named and
grouped like those of template engines.

=back

Spans of Perl functions the stylesheet calls (C<register_function>) are
children of the stylesheet's span. A transformation that fails gets status
C<error>; return values and errors are unchanged. Serializing the
result (C<output_as_bytes> and the like) is not recorded.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.template.libxslt> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
