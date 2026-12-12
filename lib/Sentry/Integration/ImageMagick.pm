package Sentry::Integration::ImageMagick;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Internal::SpanStatus ();

use B                                        ();
use List::Util                               qw(any);
use mro                                      ();
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Instrumentation::Patcher         ();

# Its wrappers sit between the application and PerlMagick: croak reports
# the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The PerlMagick modules, by the origin of their spans. GraphicsMagick's is
# a fork of ImageMagick's, with the same methods, aliases and errors and
# fewer operations. Like those of the other integrations, the origin names
# the module: traces show which of the two ran.
use constant _ORIGINS => {
  'Image::Magick'    => 'auto.image.image_magick',
  'Graphics::Magick' => 'auto.image.graphics_magick',
};

sub origins ($self) { sort values _ORIGINS->%* }

# The methods recorded, by their op. Sentry has no ops for image
# processing; these follow its category.action scheme. Each method has
# aliases (ReadImage, read, readimage), and Mogrify one per operation
# (Resize, Crop, Blur, ...): all are recorded under the name called.
# Methods a module lacks (GraphicsMagick has no Fx or Layers, ImageMagick
# no Transform) are skipped.
use constant _OPS => {
  image_read    => [qw(Read Ping BlobToImage)],
  image_write   => [qw(Write ImageToBlob)],
  image_process => [qw(
    Mogrify Montage Morph Mosaic Append Average Coalesce Transform
    Compare CompareLayers Flatten Fx Layers Smush EvaluateImages ChannelFx
  )],
};

# Methods whose arguments name files; those of the others may be blobs
use constant _FILE_METHODS => { map { ($_ => 1) } qw(Read Ping Write) };

# Formats whose argument names no file: built-in images, colors, patterns,
# a file descriptor
use constant _PSEUDO_FORMATS => {
  map { ($_ => 1) }
    qw(canvas fd fractal gradient granite hald logo magick netscape null
    pattern plasma radial-gradient rose wizard xc)
};

# Formats whose argument is text drawn into the image: it may name anyone
use constant _TEXT_FORMATS => { map { ($_ => 1) } qw(caption label pango) };

# PerlMagick reports errors as return values: "Exception <code>: ...",
# codes from 400 on are errors, those below warnings
use constant _ERROR_CODE => 400;

sub install ($self) {
  for my $module (sort keys _ORIGINS->%*) {
    Sentry::Instrumentation::Patcher::when_loaded(
      $module => sub { $self->_patch_module($module) });
  }
  return;
}

# Subclasses (e.g. adding methods GraphicsMagick lacks) inherit the
# wrapped methods: each call of a module's method is one span, whether
# the application or a method of the subclass calls it
sub _patch_module ($self, $module) {
  my %method_of = _methods_by_xsub($module);

  # Packaged PerlMagick may define the methods in a class it inherits
  # from (e.g. Image::Magick::Q16)
  my %names
    = map { ($_ => 1) } map { _names_in($_) } mro::get_linear_isa($module)->@*;
  for my $name (sort keys %names) {
    my $method = $method_of{ _xsub($module->can($name)) } or next;
    $self->_patch_alias($module, $name, $method);
  }
  return;
}

sub _names_in ($package) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return keys %{"${package}::"};
}

# The aliases of an XS method share its C function. A method listed may be
# an alias of another one (GraphicsMagick's Compare is an operation of
# Mogrify): the one listed first names them.
sub _methods_by_xsub ($module) {
  my %method_of;
  for my $op (sort keys _OPS->%*) {
    for my $method (_OPS->{$op}->@*) {
      my $xsub = _xsub($module->can($method)) or next;
      $method_of{$xsub} //= [$method, $op =~ tr/_/./r];
    }
  }
  return %method_of;
}

sub _xsub ($code) {
  return $code ? B::svref_2object($code)->XSUB : 0;
}

sub _patch_alias ($self, $module, $name, $method) {
  my ($canonical, $op) = $method->@*;
  my $origin = _ORIGINS->{$module};

  $self->patch(
    $module, $module, $name,
    {
      before => sub ($integration, $context, $image, @args) {
        my $instrumentation = $integration->instrumentation($context);
        my $parent          = $instrumentation->parent_span or return;
        my $span            = $instrumentation->start_child_span(
          $parent,
          {
            op          => $op,
            origin      => $origin,
            description => _description(
              $instrumentation->scrubber, $name, $canonical, @args
            ),
          }
        );
        return { instrumentation => $instrumentation, span => $span };
      },
      after => sub ($integration, $context, $state, $outcome) {
        $state->{span}->set_status(Sentry::Internal::SpanStatus::ERROR)
          if $state->{span}
          && $outcome->has_returned
          && is_failure($outcome->result);
      },
      finally => sub ($integration, $context, $state, $outcome) {
        $state->{instrumentation}->end_span($state->{span}, $outcome);
      },
    }
  );
  return;
}

# The method as called, with the files read or written or the operation
# Mogrify applies. Never blobs or other arguments.
sub _description ($scrubber, $name, $method, @args) {
  my @details = _details($scrubber, $name, $method, @args);
  return @details ? "$name " . join(', ', @details) : $name;
}

sub _details ($scrubber, $name, $method, @args) {
  if (_FILE_METHODS->{$method}) {
    return map { file_in_description($scrubber, $_) // () } _files(@args);
  }
  return $args[0] if $name =~ /\Amogrify(?:image)?\z/i && _is_name($args[0]);
  return;
}

# A file as ImageMagick reads it: [format:]name[frames or size], or a URL.
# The format prefix and the suffix tell nothing about the file; its name
# only with send_default_pii. The path of a URL names files and people as
# well: of a URL, scheme and host stay.
# Spec: foundations/client/data-collection/#file-path-collection
sub file_in_description ($scrubber, $name) {
  if (my ($scheme, $host, $path)
    = $name =~ m{\A([a-z][a-z0-9+.-]*)://(?:[^/?#@]*@)?([^/?#]*)([^?#]*)}i) {
    return file_in_description($scrubber, $path) if lc $scheme eq 'file';
    return "$scheme://$host/" . ($scrubber->file_name($path) // '');
  }
  return $name if $name eq '-';    # standard input or output

  # One letter is a drive of Windows
  if (my ($format, $argument) = $name =~ /\A([a-z0-9-]{2,}):(.*)\z/si) {
    return $name if _PSEUDO_FORMATS->{ lc $format };
    return "$format:" . ($scrubber->send_default_pii ? $argument : FILTERED)
      if _TEXT_FORMATS->{ lc $format };
    return "$format:" . (file_in_description($scrubber, $argument) // '');
  }

  my ($path, $suffix) = $name =~ /\A(.*?)(\[[0-9x,+\-%!<>^\@#.]*\])?\z/s;
  my $file = $scrubber->file_name($path) // return undef;
  return $file . ($suffix // '');
}

# Files are given as list or as filename option
sub _files (@args) {
  if (!(@args % 2)) {
    my %option = map { (lc $args[$_] => $args[$_ + 1]) }
      grep { !($_ % 2) && _is_name($args[$_]) } keys @args;
    return $option{filename} if _is_name($option{filename});
  }
  return grep { _is_name($_) } @args;
}

sub _is_name ($value) {
  return defined $value && !ref $value && length $value;
}

sub is_failure (@result) {
  return
    any { _is_name($_) && /\AException ([0-9]+)/ && $1 >= _ERROR_CODE } @result;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::ImageMagick - Spans for Image::Magick and Graphics::Magick

=head1 DESCRIPTION

Enabled by default. Records the expensive methods of PerlMagick as spans:
L<Image::Magick> of ImageMagick and C<Graphics::Magick> of GraphicsMagick,
a fork with the same interface. Subclasses inherit the instrumented
methods; their own methods get no span. Spans are named after the method
as called (any alias, e.g. C<Read>, C<ReadImage> or C<read>):

=over

=item * C<image.read>: C<Read> and C<Ping>, with the files read, and
C<BlobToImage>.

=item * C<image.write>: C<Write>, with the file written, and
C<ImageToBlob>.

=item * C<image.process>: every operation of C<Mogrify> (C<Resize>,
C<Crop>, C<Composite>, C<Annotate>, C<Blur>, ...; C<Mogrify> itself with
the operation's name, and C<MogrifyRegion>), C<Montage>, C<Morph>,
C<Mosaic>, C<Append>, C<Average>, C<Coalesce>, C<Compare>,
C<CompareLayers>, C<Flatten>, C<Fx>, C<Layers>, C<Smush>,
C<EvaluateImages> and C<ChannelFx> of Image::Magick, C<Transform> of
Graphics::Magick, as far as the module has them.

=back

Attribute access (C<Get>, C<Set>), C<Clone> and analysis methods get no
span. Files are named by their base name only with
L<Sentry::SDK/"send_default_pii">, else by a common extension (see
L<Sentry::DataScrubber/"file_name">): C<Write [Filtered].png>. Format
prefixes and frame or size suffixes stay (C<png:[Filtered]>,
C<[Filtered].gif[0]>), as do built-in images, colors and patterns
(C<rose:>, C<xc:red>); the text of C<label:>, C<caption:> and C<pango:>
only with C<send_default_pii>. Of URLs, scheme and host stay and the file
is named the same way (C<https://cdn.example.com/[Filtered].jpg>). Blobs,
geometry and other arguments are never recorded.

PerlMagick reports errors as return value (C<Exception 4xx: ...>): a
call returning an error (code 400 or higher, not a warning) gets status
C<error>. Return values are unchanged. Outside of a span, calls
are not recorded.

Graphics::Magick is not on CPAN: GraphicsMagick builds it from its
sources, distributions package it (e.g. Debian's
C<libgraphics-magick-perl>).

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 FOR TESTS

For the SDK's own tests; not for applications.

=head2 file_in_description

  Sentry::Integration::ImageMagick::file_in_description($scrubber, $name);

How a span names the file C<$name> as ImageMagick reads it, with the
L<Sentry::DataScrubber> C<$scrubber>; undef if it names none.

=head2 is_failure

  Sentry::Integration::ImageMagick::is_failure(@result);

Whether what a method returned reports an error, not a warning.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

The spans of Image::Magick have the origin C<auto.image.image_magick>,
those of Graphics::Magick C<auto.image.graphics_magick> (see
L<Sentry::Integration::Base/"origin">).

=cut
