use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Image::Magick; 1 }
    or Test::More::plan(skip_all => 'Image::Magick is not installed');
}

use Cwd        qw(getcwd);
use File::Temp qw(tempdir);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test;

# What applications add in a subclass: methods calling PerlMagick's, and
# overrides calling them as next method
package Local::Thumbnail {
  use Sentry::Base;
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

# [op, description, status, parent's description] of the spans
sub recorded_spans ($code) {
  my $transaction = Sentry::Scope->get_current_scope->start_transaction(
    { name => 'GET /', op => 'http.server' });
  my @result = Sentry::Scope->with_scope(sub ($scope) {
    $scope->set_span($transaction);
    return $code->();
  });
  $transaction->finish;

  my ($event) = $sentry->transactions->@*;
  my %description_of
    = map { ($_->{span_id} => $_->{description}) } $event->{spans}->@*;
  $description_of{ $event->{contexts}{trace}{span_id} } = 'transaction';

  return [
    [
      map { [
        $_->@{qw(op description status origin)},
        $description_of{ $_->{parent_span_id} }
      ] } $event->{spans}->@*
    ],
    @result
  ];
}

my $path = tempdir(CLEANUP => 1);
my $cwd  = getcwd;

sub span_of ($op, $description, $status = undef) {
  return [$op, $description, $status, 'auto.image.image_magick', 'transaction'];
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
          span_of('image.write',   "Write out.png"),
          span_of('image.write',   "WriteImage again.png"),
        ],
        [('') x 6],
      ];
  };

  it 'records no blobs and masks ids in file names without PII' => sub {
    $image->Read('rose:');
    my ($blob) = $image->ImageToBlob(magick => 'png');

    is_deeply recorded_spans(sub {
      my $copy = Image::Magick->new;
      $copy->BlobToImage($blob);
      $copy->Write("1234567.png");
      $copy->Write("1234567");
      return;
      })->[0],
      [
        span_of('image.read',  'BlobToImage'),
        span_of('image.write', 'Write *.png'),
        span_of('image.write', 'Write *'),
      ];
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
      [
        [span_of('image.read', "Read missing.png", 'internal_error')],
        'Exception 435'
      ];
    is_deeply [Sentry::Integration::ImageMagick::_failed('Exception 350: x')],
      [''];
  };

  it 'calls Image::Magick directly outside of a transaction' => sub {
    is_deeply [
      $image->Read('rose:'), $image->Get('columns'),
      scalar $sentry->envelopes->@*
      ],
      ['', 70, 0];
  };
};

runtests;
