use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Web::RequestData;

describe 'Sentry::Web::RequestData' => sub {
  describe 'parse_query' => sub {
    it 'decodes UTF-8 and keeps other bytes' => sub {
      is_deeply(
        Sentry::Web::RequestData->parse_query(
          'q=%C3%A4+b&q=x&latin=%E4&empty&=nameless'),
        { q => ["\x{e4} b", 'x'], latin => "\xe4", empty => '' }
      );
    };
  };
};

runtests;
