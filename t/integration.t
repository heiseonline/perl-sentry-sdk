# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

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
