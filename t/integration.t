use Mojo::File ();
# curfile is missing in Mojolicious 8
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;
use Local::Spec;

use Mojo::UserAgent;
use Sentry::Integration::Base;
use Sentry::SDK;

{

  package My::Integration;
  use Mojo::Base 'Sentry::Integration::Base', -signatures;

  has calls => 0;

  sub setup_once ($self, @) {
    $self->calls($self->calls + 1);
  }
}

describe 'default_integrations => 0' => sub {
  it 'installs only the custom integrations' => sub {
    my $original_start = Mojo::UserAgent->can('start');
    my $custom         = My::Integration->new;

    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [$custom],
    });

    is_deeply [
      $SIG{__DIE__}, Mojo::UserAgent->can('start') == $original_start,
      $custom->calls
      ],
      [undef, 1, 1];
  };
};

runtests;
