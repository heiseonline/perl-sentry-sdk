use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Archive::Zip; 1 }
    or plan skip_all => 'Archive::Zip not installed';
}

use Archive::Zip   qw(:ERROR_CODES);
use Cwd            qw(getcwd);
use File::Temp     qw(tempdir);
use Local::Options qw(set_options);
use Local::Scopes  qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::ArchiveZip;
use Sentry::Scope;
use Sentry::Tracing::Span;

my $integration;

sub with_client () {
  fresh_scopes();
  $integration = Sentry::Integration::ArchiveZip->new;
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(_options => { integrations => [$integration] }));
  return;
}
with_client();
$integration->setup_once(sub { });

# Spans as [op, description, data, status, origin]
sub spans ($span) {
  return [map { [$_->op, $_->description, $_->data, $_->status, $_->origin] }
      $span->spans->@*];
}

describe 'Sentry::Integration::ArchiveZip' => sub {
  my ($dir, $span);

  # A zip of two members, written without the integration
  my $make_zip = sub ($name) {
    my $zip = Archive::Zip->new;
    $zip->addString('one' x 10, 'a/one.txt');
    $zip->addString('two',      'a/two.txt');
    Sentry::Scope->get_current_scope->set_span(undef);
    $zip->writeToFileNamed("$dir/$name") == AZ_OK or die;
    Sentry::Scope->get_current_scope->set_span($span);
    return "$dir/$name";
  };

  before each => sub {
    with_client();
    $dir  = tempdir(CLEANUP => 1);
    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
  };

  it 'records writing an archive as one span' => sub {
    my $zip = Archive::Zip->new;
    $zip->addString('content', 'one.txt');
    my $status = $zip->writeToFileNamed("$dir/out.zip");

    is_deeply [$status, spans($span)],
      [
        AZ_OK,
        [[
          'file.zip.write', 'out.zip',
          { 'file.size' => -s "$dir/out.zip", 'file.zip.member_count' => 1 },
          undef, 'auto.file.archive_zip'
        ]]
      ];
  };

  it 'records reading an archive, also by the constructor' => sub {
    my $file = $make_zip->('in.zip');
    my $zip  = Archive::Zip->new($file);
    my $data = { 'file.size' => -s $file, 'file.zip.member_count' => 2 };

    is_deeply [$zip->numberOfMembers, spans($span)],
      [2, [['file.zip.read', 'in.zip', $data, undef, 'auto.file.archive_zip']]];
  };

  it 'records extracting, member by member or the tree' => sub {
    my $zip = Archive::Zip->new($make_zip->('in.zip'));
    $span->spans([]);
    my $cwd = getcwd;
    chdir $dir or die $!;

    my @status = (
      $zip->extractTree('a/', 'tree/'),
      $zip->memberNamed('a/one.txt')->extractToFileNamed("$dir/single.txt"),
    );
    chdir $cwd or die $!;

    my $archive
      = { 'file.size' => -s "$dir/in.zip", 'file.zip.member_count' => 2 };
    is_deeply [\@status, spans($span), -s "$dir/tree/one.txt"],
      [
        [AZ_OK, AZ_OK],
        [
          [
            'file.zip.extract', 'in.zip',
            $archive,           undef,
            'auto.file.archive_zip'
          ],
          [
            'file.zip.extract',    'single.txt',
            { 'file.size' => 30 }, undef,
            'auto.file.archive_zip'
          ],
        ],
        30
      ];
  };

  it 'records walking a directory tree' => sub {
    mkdir "$dir/src" or die $!;
    for my $name (qw(x y)) {
      open my $fh, '>', "$dir/src/$name" or die $!;
      print {$fh} $name;
      close $fh or die $!;
    }
    my $zip = Archive::Zip->new;

    is_deeply [$zip->addTree("$dir/src", 'src'), spans($span)],
      [
        AZ_OK,
        [[
          'file.zip.add',                   'src',
          { 'file.zip.member_count' => 3 }, undef,
          'auto.file.archive_zip'
        ]]
      ];
  };

  it 'sets internal_error for status codes other than AZ_OK' => sub {
    my $zip = Archive::Zip->new;
    local $SIG{__WARN__} = sub (@) { };    # Archive::Zip warns by default
    my $status = $zip->read("$dir/missing.zip");

    is_deeply [$status, spans($span)],
      [
        AZ_IO_ERROR,
        [[
          'file.zip.read',                  'missing.zip',
          { 'file.zip.member_count' => 0 }, 'internal_error',
          'auto.file.archive_zip'
        ]]
      ];
  };

  it 'takes the status also when the application ignores it' => sub {
    local $SIG{__WARN__} = sub (@) { };
    Archive::Zip->new->read("$dir/missing.zip");
    is $span->spans->[0]->status, 'internal_error';
  };

  it 'takes the file names of arguments given as hash' => sub {
    my $zip = Archive::Zip->new;
    $zip->addString('content', 'one.txt');
    $zip->writeToFileNamed({ filename => "$dir/out.zip" });
    $zip->memberNamed('one.txt')
      ->extractToFileNamed({ name => "$dir/extracted.txt" });

    is_deeply [map { $_->description } $span->spans->@*],
      ['out.zip', 'extracted.txt'];
  };

  it 'records nothing without a client' => sub {
    Sentry::Scope->get_global_scope->set_client(undef);
    is_deeply [Archive::Zip->new->writeToFileNamed("$dir/out.zip"),
      $span->spans],
      [AZ_OK, []];
  };

  it 'adds the path with send_default_pii' => sub {
    set_options(Sentry::Scope->get_client, send_default_pii => 1);
    my $zip = Archive::Zip->new;
    $zip->writeToFileNamed("$dir/out.zip");

    is_deeply $span->spans->[0]->data,
      {
        'file.path'             => "$dir/out.zip",
        'file.size'             => -s "$dir/out.zip",
        'file.zip.member_count' => 0
      };
  };

  it 'names no file for file handles' => sub {
    open my $fh, '+>', "$dir/out.zip" or die $!;
    my $zip = Archive::Zip->new;
    $zip->addString('content', 'one.txt');

    is_deeply [$zip->writeToFileHandle($fh), spans($span)],
      [
        AZ_OK,
        [[
          'file.zip.write',                 undef,
          { 'file.zip.member_count' => 1 }, undef,
          'auto.file.archive_zip'
        ]]
      ];
  };
};

runtests;
