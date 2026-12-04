# The shop's images: a subclass of Graphics::Magick, whose methods the SDK
# instruments through the inheritance
package My::Shop::Avatar;

use strict;
use warnings;
use parent 'Graphics::Magick';

# A square thumbnail of the image read, as PNG
sub thumbnail {
  my ($self, $size) = @_;
  my $thumbnail = $self->Clone;
  $thumbnail->Resize(geometry => "${size}x$size");
  return ($thumbnail->ImageToBlob(magick => 'png'))[0];
}

1;
