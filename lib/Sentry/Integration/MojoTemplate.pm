package Sentry::Integration::MojoTemplate;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

has fix_stacktrace => 1;

sub install ($self) {
  $self->patch(
    'Mojo::Template', 'Mojo::Template', 'render',
    sub ($integration, $hub, $orig, $mojo_template, @args) {
      my $namespace = $mojo_template->namespace;

      # Errors raised while rendering belong to the template's span
      return $hub->with_scope(sub ($scope) {
        return $integration->in_span(
          $hub,
          {
            op          => 'template.render',
            description => $mojo_template->name,
            data =>
              { compiled => $mojo_template->compiled ? 'yes' : 'no' },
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

sub _fix_template_stack_frames($namespace, $exc) {
  for my $frame ($exc->frames->@*) {
    # Frames coming from Mojo templates will have their module set to
    # $namespace which is not very useful since it will be the same for all
    # templates. Additionally, if using Mojolicious::Plugin::EPRenderer, the
    # namespace will contain a hash value, which means it will mess up issue
    # grouping.
    # Remove module and subroutine from the frame so that Sentry falls back
    # to using the filename in the UI and for grouping.
    if ($frame->[0] && $frame->[0] eq $namespace && $frame->[1]) {
      $frame->[0] = '';    # module
      $frame->[3] = '';    # subroutine
    } elsif ($frame->[3]) {
      # Remove namespace from subroutine name
      $frame->[3] =~ s/^\Q$namespace\E:://;
    }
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

=cut
