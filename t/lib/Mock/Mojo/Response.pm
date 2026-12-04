package Mock::Mojo::Response;
use Mojo::Base -base, -signatures;

use Mojo::Headers;

has code     => 200;
has is_error => 0;
has json     => sub { {} };
has headers  => sub { Mojo::Headers->new };
has error    => undef;
has body     => '';

1;
