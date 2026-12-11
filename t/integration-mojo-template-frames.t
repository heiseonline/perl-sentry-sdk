use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;
use Local::NeedsMojolicious;

use File::Temp qw(tempdir);
use Mojo::Template;
use Mojolicious;
use Sentry::SDK;
use Sentry::Transport::Memory;

my $template_dir = tempdir(CLEANUP => 1);
my %templates    = (
  'object.html.ep' => "object\n<%= fail_with_object() %>\n",
  'string.html.ep' => "string\n<%= fail_with_string() %>\n",
);

for my $name (keys %templates) {
  open my $fh, '>', "$template_dir/$name" or die $!;
  print {$fh} $templates{$name};
  close $fh or die $!;
}

my $transport;
my (%THROW_LINE, %HELPER_LINE);

{

  package My::Error;
  sub new ($class) { bless {}, $class }

  package My::Shop;
  sub fail_with_object { $THROW_LINE{object} = __LINE__; die My::Error->new }
  sub fail_with_string { $THROW_LINE{string} = __LINE__; die "no stock\n" }
}

# The in-app frames of the events of failed renders by the same app (which
# caches the compiled template), from the template on
sub frames_of_renders ($template, $renders = 1) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->renderer->paths([$template_dir]);
  $app->helper(fail_with_object =>
      sub ($c) { $HELPER_LINE{object} = __LINE__; My::Shop::fail_with_object() }
  );
  $app->helper(fail_with_string =>
      sub ($c) { $HELPER_LINE{string} = __LINE__; My::Shop::fail_with_string() }
  );

  $transport->clear;
  for (1 .. $renders) {
    eval { $app->build_controller->render_to_string($template); 1 }
      or Sentry::SDK->capture_exception($@);
  }
  return [map { _from_template($template, thrown_exception($_)) }
      $transport->events->@*];
}

sub _from_template ($template, $exception) {
  my @frames = grep { $_->{in_app} } $exception->{stacktrace}{frames}->@*;
  shift @frames
    while @frames && ($frames[0]{module} // '') ne "$template.html.ep";
  return [map { [$_->@{qw(module function lineno)}] } @frames];
}

sub frames_from_template ($kind) {
  return [
    ["$kind.html.ep", undef,                       2],
    [undef,           'main::__ANON__',            $HELPER_LINE{$kind}],
    ['My::Shop',      "My::Shop::fail_with_$kind", $THROW_LINE{$kind}],
  ];
}

describe 'Sentry::Integration::MojoTemplate' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      dsn => 'https://key@sentry.example.com/1', transport => $transport, });
  };

  describe 'stack traces of template errors' => sub {

    # Mojo::Template's die handler hides the SDK's while a template runs:
    # an object it lets through was only seen rethrown by the renderer
    it 'name the place an object was thrown in code a template called' =>
      sub {
        my $frames = frames_of_renders('object');
        is_deeply $frames, [frames_from_template('object')];
      };

    it 'name it also for templates the renderer cached' => sub {
      my $frames = frames_of_renders('object', 2);
      is_deeply $frames, [map { frames_from_template('object') } 1 .. 2];
    };

    # Mojo::Template makes a Mojo::Exception of them, with their stack: as
    # before, the SDK's handler in front must not change that
    it 'name the place a string was thrown in code a template called' => sub {
      my $frames = frames_of_renders('string');
      is_deeply $frames, [frames_from_template('string')];
    };

    it "leave the template's prepend as it was" => sub {
      my $mt = Mojo::Template->new(prepend => 'my $x = 1;');
      is_deeply [$mt->render('<%= $x %>'), $mt->prepend],
        ["1\n", 'my $x = 1;'];
    };
  };
};

runtests;
