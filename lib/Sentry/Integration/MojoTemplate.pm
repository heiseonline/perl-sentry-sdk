package Sentry::Integration::MojoTemplate;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Scope      ();
use Sentry::Stacktrace ();

has fix_stacktrace => 1;

sub install ($self) {
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'render',
    sub ($integration, $orig, $mojo_template, @args) {
      my $namespace = $mojo_template->namespace;

      # Errors raised while rendering belong to the template's span
      return Sentry::Scope->with_scope(sub ($scope) {
        return $integration->in_span(
          {
            op          => 'template.render',
            description => $mojo_template->name,
            data => { compiled => $mojo_template->compiled ? 'yes' : 'no' },
          },
          sub ($span) {
            $scope->set_span($span) if $span;
            my $output = $orig->($mojo_template, @args);

            # Mojo::Template returns exceptions instead of throwing them
            Sentry::Integration::Base::guarded(
              sub { _fix_template_stack_frames($namespace, $output) })
              if $integration->fix_stacktrace
              && ref $output
              && $output->isa('Mojo::Exception');

            return $output;
          },
        );
      });
    }
  );

  return;
}

# What the wrapper uses of templates and their exceptions
sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Mojo::Template',  qw(namespace name compiled)],
    ['Mojo::Exception', qw(frames)],
  );
}

# The namespace of template code is the same for all templates, and the one
# of Mojolicious::Plugin::EPRenderer contains a hash value, which would mess up
# issue grouping. Without module and function, Sentry falls back to the
# template's filename. In caller() layout a frame names the subroutine called
# there, so the one compiled from a template shows up in its calling frame.
sub _fix_template_stack_frames($namespace, $exc) {
  for my $frame ($exc->frames->@*) {
    $frame->[0] = '' if $frame->[0] && $frame->[0] eq $namespace && $frame->[1];

    my $subroutine = \$frame->[Sentry::Stacktrace::CALLER_SUBROUTINE];
    next              if !$$subroutine || $$subroutine !~ s/^\Q$namespace\E:://;
    $$subroutine = '' if $$subroutine eq '__ANON__';
  }
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoTemplate - Spans for Mojo::Template

=head1 DESCRIPTION

Enabled by default. Records rendering of L<Mojo::Template> templates as span
(op C<template.render>). Errors raised while rendering are captured with the
template's span.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 fix_stacktrace

Removes the generated sandbox namespace from frames of template exceptions,
so that issues are grouped by template file and not by the random namespace.
Default: 1.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=cut
