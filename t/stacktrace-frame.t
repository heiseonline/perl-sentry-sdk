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

use Mock::Sentry::SourceFileRegistry;
use Mojo::JSON qw(decode_json encode_json false true);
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

  it 'omits the function of code outside of subroutines' => sub {
    $frame->function(undef)->in_app(0);
    my $json = decode_json(encode_json($frame));

    is_deeply [exists $json->{function}, $json->{in_app}], ['', false];
  };
};

runtests;
