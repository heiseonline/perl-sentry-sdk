package MyIntegration;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

# A custom integration: records calls of MyLib::foo2 as spans and
# breadcrumbs. See Sentry::Integration::Base.
sub install ($self) {
  $self->patch(
    'MyLib', 'MyLib', 'foo2',
    sub ($integration, $orig, @args) {
      return $integration->in_span(
        { op => 'function', description => 'MyLib::foo2' },
        sub ($span) { $orig->(@args) },
        sub ($span, $error, @) {
          $integration->add_breadcrumb({
            category => 'mylib',
            message  => 'foo2 ' . ($error ? 'died' : 'returned'),
          })
            if $integration->breadcrumbs;
        },
      );
    }
  );
}

1;
