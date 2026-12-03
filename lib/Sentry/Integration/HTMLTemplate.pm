package Sentry::Integration::HTMLTemplate;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util  qw(reftype);
use Sentry::Scope ();

# Its wrappers sit between the application and HTML::Template: croak
# reports the application's line, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.template.html_template'}

use constant _INLINE => '<inline>';

# Set while HTML::Template renders a TMPL_LOOP: it renders each row with
# output() of a template of its own, which must not get a span per row.
# Reset for what a row renders, e.g. code called for its parameters.
our $In_loop;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

  # new() reads and parses the template (or takes it from a cache)
  $self->patch(
    'HTML::Template',
    'HTML::Template',
    'new',
    sub ($integration, $orig, @args) {
      return $integration->_in_template_span(
        'template.parse',
        sub { _name_of_options(@args[1 .. $#args]) },
        sub { $orig->(@args) }
      );
    }
  );

  $self->patch(
    'HTML::Template',
    'HTML::Template',
    'output',
    sub ($integration, $orig, $template, @args) {
      my $is_row = $In_loop;
      local $In_loop = 0;    ## no critic (Variables::ProhibitLocalVars)
      return $orig->($template, @args) if $is_row;

      return $integration->_in_template_span(
        'template.render',
        sub { _name_of_template($template) },
        sub { $orig->($template, @args) }
      );
    }
  );

  $self->patch(
    'HTML::Template',
    'HTML::Template::LOOP',
    'output',
    sub ($integration, $orig, @args) {
      local $In_loop = 1;    ## no critic (Variables::ProhibitLocalVars)
      return $orig->(@args);
    }
  );

  return;
}

# Renders in the template's span, so that spans and errors of the code it
# calls (e.g. code refs in parameters) belong to it
sub _in_template_span ($self, $op, $describe, $code) {
  return $code->() if !$self->tracing || !Sentry::Scope->get_active_span;

  return Sentry::Scope->with_scope(sub ($scope) {
    return $self->in_span(
      {
        op          => $op,
        description => Sentry::Integration::Base::guarded($describe),
      },
      sub ($span) {
        $scope->set_span($span) if $span;
        return $code->();
      },
    );
  });
}

# HTML::Template keeps the options with lower case names in the object;
# templates from text or a file handle have no file name
sub _name_of_template ($template) {
  my $options = (reftype $template // '') eq 'HASH' && $template->{options};
  return _name(ref $options eq 'HASH' ? $options->{filename} : undef);
}

# The options of new() are pairs, their names case insensitive
sub _name_of_options (@options) {
  my %options;
  while (my ($name, $value) = splice @options, 0, 2) {
    $options{ lc $name } = $value if defined $name;
  }
  return _name($options{filename});
}

sub _name ($filename) {
  return defined $filename && !ref $filename ? $filename : _INLINE;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::HTMLTemplate - Spans for HTML::Template

=head1 DESCRIPTION

Enabled by default. Records L<HTML::Template> (and subclasses such as
L<HTML::Template::Expr>) as spans named after the template file, as passed
to C<new> (C<filename>), or C<< <inline> >> for templates from text, an
array or a file handle. Template content and parameters are never recorded.

=over

=item * C<template.parse>: C<new>, which reads and parses the template and
its C<TMPL_INCLUDE>s, or takes it from one of HTML::Template's caches.

=item * C<template.render>: C<output>. The rows of a C<TMPL_LOOP> get no
spans of their own.

=back

Spans of code called while rendering (e.g. code references passed as
parameters) are children of the template's span. Return values and errors
of HTML::Template are unchanged. L<CGI::Application>'s C<load_tmpl> uses
HTML::Template by default and is covered; for L<HTML::Template::Pro> see
L<Sentry::Integration::HTMLTemplatePro>.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.template.html_template>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
