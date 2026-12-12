use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::SourceFileRegistry;
use Sentry::Internal::JSON qw(decode_json encode_json false true);
use Sentry::Internal::Stacktrace::Frame;

describe 'Sentry::Internal::Stacktrace::Frame' => sub {
  my $registry;
  my $frame;

  # The frame of the examples, with %args instead
  my $frame_with = sub (%args) {
    return Sentry::Internal::Stacktrace::Frame->new(
      source_file_registry => $registry,
      module               => 'My::Module',
      abs_path             => '/app/lib/My/Module.pm',
      filename             => 'lib/My/Module.pm',
      line                 => 12,
      function             => 'My::Module::run',
      in_app               => 1,
      %args,
    );
  };

  before each => sub {
    $registry = Mock::Sentry::SourceFileRegistry->new;
    $frame    = $frame_with->();
  };

  it 'serializes to a Sentry frame with source context' => sub {
    is_deeply decode_json(encode_json($frame)),
      {
        in_app       => true,
        abs_path     => '/app/lib/My/Module.pm',
        filename     => 'lib/My/Module.pm',
        lineno       => 12,
        module       => 'My::Module',
        function     => 'My::Module::run',
        pre_context  => 'pre context',
        context_line => 'context line',
        post_context => 'post context',
      };
  };

  it 'reads the source context of the absolute path' => sub {
    encode_json($frame);
    is_deeply $registry->requests,
      [{ file => '/app/lib/My/Module.pm', line => 12, is_template => 0 }];
  };

  it 'reads that of a template as one' => sub {
    encode_json($frame_with->(is_template => 1));
    is_deeply $registry->requests,
      [{ file => '/app/lib/My/Module.pm', line => 12, is_template => 1 }];
  };

  it 'carries the variables of the frame' => sub {
    is_deeply decode_json(encode_json($frame_with->(vars => { '$id' => 7 })))
      ->{vars}, { '$id' => 7 };
  };

  # E.g. a template whose engine tells no line: line 0 would show the last
  # line of the file as its source
  it 'sends neither line nor source context of a frame without a line' =>
    sub {
      $frame->line(undef);
      is_deeply [decode_json(encode_json($frame)), $registry->requests],
      [
        {
          in_app   => true,
          abs_path => '/app/lib/My/Module.pm',
          filename => 'lib/My/Module.pm',
          module   => 'My::Module',
          function => 'My::Module::run',
        },
        []
      ];
    };

  # Relay rejects lines as text, e.g. one a template engine's message names
  it 'sends the line as number, also one of text' => sub {
    my ($line) = 'error at template line 30.' =~ /line ([0-9]+)/;
    $frame->line($line);
    is encode_json($frame),
      encode_json({
        in_app       => true,
        abs_path     => '/app/lib/My/Module.pm',
        filename     => 'lib/My/Module.pm',
        lineno       => 30,
        module       => 'My::Module',
        function     => 'My::Module::run',
        pre_context  => 'pre context',
        context_line => 'context line',
        post_context => 'post context',
      });
  };

  # E.g. for code.line.number of spans
  it 'holds the line as number, also one given as text' => sub {
    my ($line) = 'error at template line 30.' =~ /line ([0-9]+)/;
    my $made = Sentry::Internal::Stacktrace::Frame->new(line => $line);
    is encode_json([
      $made->line, $frame->line("$line")->line, $frame->line('9' x 20)->line
    ]), '[30,30,null]';
  };

  it 'sends neither line nor source context of a line that is none' => sub {
    $frame = Sentry::Internal::Stacktrace::Frame->new(
      source_file_registry => $registry,
      module               => 'My::Module',
      abs_path             => '/app/lib/My/Module.pm',
      filename             => 'lib/My/Module.pm',
      line                 => '30 or so',
      function             => 'My::Module::run',
      in_app               => 1,
    );
    is_deeply [encode_json($frame), $registry->requests],
      [
        encode_json({
          in_app   => true,
          abs_path => '/app/lib/My/Module.pm',
          filename => 'lib/My/Module.pm',
          module   => 'My::Module',
          function => 'My::Module::run',
        }),
        []
      ];
  };

  it 'sends no path and no source context of a frame without a file' => sub {
    $frame = $frame_with->(
      abs_path => undef,
      filename => 'page.tmpl',
      module   => 'page.tmpl',
      function => undef
    );
    is_deeply [decode_json(encode_json($frame)), $registry->requests],
      [
        {
          in_app   => true,
          filename => 'page.tmpl',
          lineno   => 12,
          module   => 'page.tmpl',
        },
        []
      ];
  };

  # Sentry takes null as missing: no need to send it
  it 'sends no module of a frame without one' => sub {
    is_deeply decode_json(encode_json($frame_with->(module => undef))),
      {
        in_app       => true,
        abs_path     => '/app/lib/My/Module.pm',
        filename     => 'lib/My/Module.pm',
        lineno       => 12,
        function     => 'My::Module::run',
        pre_context  => 'pre context',
        context_line => 'context line',
        post_context => 'post context',
      };
  };

  it 'omits the function of code outside of subroutines' => sub {
    my $json
      = decode_json(encode_json($frame_with->(function => undef, in_app => 0)));

    is_deeply [exists $json->{function}, $json->{in_app}], ['', false];
  };
};

runtests;
