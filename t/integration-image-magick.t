use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Image::Magick; 1 }
    or Test::More::plan(skip_all => 'Image::Magick is not installed');
}

use Cwd             qw(getcwd);
use File::Temp      qw(tempdir);
use Local::Recorded qw(recorded_spans);
use Sentry::DataScrubber;
use Sentry::SDK;
use Sentry::Test;

# What applications add in a subclass: methods calling PerlMagick's, and
# overrides calling them as next method
package Local::Thumbnail {
  use Sentry::Internal::Base;
  use mro ();

  our @ISA = qw(Image::Magick);

  sub thumbnail ($self, $file) {
    my $error = $self->Read($file);
    return $error if $error;
    my $thumbnail = $self->Clone;
    $thumbnail->Resize(geometry => '10x10');
    return $thumbnail->ImageToBlob(magick => 'png');
  }

  sub Read ($self, @files) {
    return $self->next::method(@files);
  }
}

my $sentry;

my $path = tempdir(CLEANUP => 1);
my $cwd  = getcwd;

sub span_of ($op, $description, $status = 'ok') {
  return [$op, $description, $status, 'auto.image.image_magick', 'root'];
}

describe 'Sentry::Integration::ImageMagick' => sub {
  my $image;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    $image  = Image::Magick->new;
    chdir $path or die "$path: $!";
  };

  after each => sub {
    chdir $cwd or die "$cwd: $!";
  };

  it 'records reading, processing and writing under the name called' => sub {
    is_deeply recorded_spans(sub {
      my @status = (
        $image->Read('rose:'),
        $image->Resize(geometry => '10x10'),
        $image->BlurImage(radius => 1),
        $image->Mogrify('Crop', geometry => '5x5+0+0'),
        $image->Write(filename => "out.png"),
        $image->WriteImage("again.png"),
      );
      return \@status;
      }),
      [
        [
          span_of('image.read',    'Read rose:'),
          span_of('image.process', 'Resize'),
          span_of('image.process', 'BlurImage'),
          span_of('image.process', 'Mogrify Crop'),
          span_of('image.write',   "Write [Filtered].png"),
          span_of('image.write',   "WriteImage [Filtered].png"),
        ],
        [('') x 6],
      ];
  };

  # Spec: foundations/client/data-collection/#file-path-collection
  it 'records no blobs and no file names without PII' => sub {
    $image->Read('rose:');
    my ($blob) = $image->ImageToBlob(magick => 'png');

    is_deeply recorded_spans(sub {
      my $copy = Image::Magick->new;
      $copy->BlobToImage($blob);
      $copy->Write("$path/jane-doe.png");
      $copy->Write('png:jane-doe');
      $copy->Read('jane-doe.png[0]', 'xc:red');
      return;
      })->[0],
      [
        span_of('image.read',  'BlobToImage'),
        span_of('image.write', 'Write [Filtered].png'),
        span_of('image.write', 'Write png:[Filtered]'),
        span_of('image.read',  'Read [Filtered].png[0], xc:red'),
      ];
  };

  it 'records the base names of files with PII' => sub {
    $sentry
      = Sentry::Test->start({ traces_sample_rate => 1, send_default_pii => 1 });
    $image->Read('rose:');

    is_deeply recorded_spans(sub {
      $image->Write("$path/jane-doe.png");
      $image->Read("png:$path/jane-doe.png");
      return;
      })->[0],
      [
        span_of('image.write', 'Write jane-doe.png'),
        span_of('image.read',  'Read png:jane-doe.png'),
      ];
  };

  # Built-in images, colors and patterns name no file; text drawn may name
  # anyone, and so may the paths of URLs
  it 'tells pseudo formats from files' => sub {
    my @cases = (
      ['rose:',             'rose:',             'rose:'],
      ['xc:red',            'xc:red',            'xc:red'],
      ['gradient:red-blue', 'gradient:red-blue', 'gradient:red-blue'],
      [
        'pattern:checkerboard', 'pattern:checkerboard',
        'pattern:checkerboard'
      ],
      ['fd:3',               'fd:3',                'fd:3'],
      ['-',                  '-',                   '-'],
      ['label:Jane Doe',     'label:[Filtered]',    'label:Jane Doe'],
      ['caption:Jane',       'caption:[Filtered]',  'caption:Jane'],
      ['tiff:/srv/jane.tif', 'tiff:[Filtered].tif', 'tiff:jane.tif'],
      [
        'https://user:pw@cdn.example.com/users/jane/0123456789abcdef.jpg?t=x',
        'https://cdn.example.com/[Filtered].jpg',
        'https://cdn.example.com/0123456789abcdef.jpg'
      ],
      ['file:///home/jane/jane-doe.png', '[Filtered].png', 'jane-doe.png'],
      ['C:\\Users\\jane.bmp',            '[Filtered].bmp', 'jane.bmp'],
      ['jane.gif[0-2]',     '[Filtered].gif[0-2]',         'jane.gif[0-2]'],
      ['jane.png[100x100]', '[Filtered].png[100x100]',     'jane.png[100x100]'],
      ['jane.png[jane]',    '[Filtered]',                  'jane.png[jane]'],
      ['/',                 undef,                         undef],
    );
    my %scrubber = map {
      ($_ => Sentry::DataScrubber->new(send_default_pii => $_ eq 'pii'))
    } qw(without pii);

    is_deeply [
      map {
        my $name = $_->[0];
        [
          $name,
          map {
            Sentry::Integration::ImageMagick::file_in_description(
              $scrubber{$_}, $name)
          } qw(without pii)
        ]
      } @cases
      ],
      \@cases;
  };

  it 'records the calls of subclasses once, not their own methods' => sub {
    my $thumbnail = Local::Thumbnail->new;

    is_deeply recorded_spans(sub {
      my $blob = $thumbnail->thumbnail('rose:');
      return [length $blob > 0, $thumbnail->Get('columns')];
      }),
      [
        [
          span_of('image.read',    'Read rose:'),
          span_of('image.process', 'Resize'),
          span_of('image.write',   'ImageToBlob'),
        ],
        [!!1, 70],
      ];
  };

  it 'marks errors, but not warnings, and returns them unchanged' => sub {
    my $result = recorded_spans(sub {
      return scalar $image->Read("missing.png");
    });

    is_deeply [$result->[0], $result->[1] =~ /\A(Exception 4[0-9]{2}):/],
      [[span_of('image.read', "Read [Filtered].png", 'error')],
        'Exception 435'];
    is_deeply [
      Sentry::Integration::ImageMagick::is_failure('Exception 350: x')
    ], [''];
  };

  it 'calls Image::Magick directly outside of a span' => sub {
    is_deeply [
      $image->Read('rose:'), $image->Get('columns'),
      scalar $sentry->envelopes->@*
      ],
      ['', 70, 0];
  };
};

runtests;
