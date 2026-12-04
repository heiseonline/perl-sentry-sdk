use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::SourceFileRegistry;
use Sentry::JSON qw(decode_json encode_json false true);
use Sentry::Stacktrace::Frame;

describe 'Sentry::Stacktrace::Frame' => sub {
  my $registry;
  my $frame;

  before each => sub {
    $registry = Mock::Sentry::SourceFileRegistry->new;
    $frame    = Sentry::Stacktrace::Frame->new(
      _source_file_registry => $registry,
      module                => 'My::Module',
      abs_path              => '/app/lib/My/Module.pm',
      filename              => 'lib/My/Module.pm',
      line                  => 12,
      function              => 'My::Module::run',
      in_app                => 1,
    );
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
      [{ file => '/app/lib/My/Module.pm', line => 12 }];
  };

  it 'carries the variables of the frame' => sub {
    $frame->vars({ '$id' => 7 });
    is_deeply decode_json(encode_json($frame))->{vars}, { '$id' => 7 };
  };

  it 'omits the function of code outside of subroutines' => sub {
    $frame->function(undef)->in_app(0);
    my $json = decode_json(encode_json($frame));

    is_deeply [exists $json->{function}, $json->{in_app}], ['', false];
  };
};

runtests;
