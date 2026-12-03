use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::CpuTime qw(cpu_seconds);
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

  describe 'parse_cookies' => sub {
    it 'splits at semicolons' => sub {
      is_deeply(
        Sentry::Web::RequestData->parse_cookies(' a=1 ;b=x=y;  a=2; ;flag'),
        { a => [1, 2], b => 'x=y', flag => '' });
    };

    it 'takes linear time on inner spaces' => sub {
      my $header = 'a' . (' ' x 65536) . 'b=1;c=2';
      my $cookies;
      cmp_ok cpu_seconds(
        sub { $cookies = Sentry::Web::RequestData->parse_cookies($header) }),
        '<', 0.1;
      is_deeply $cookies, { 'a' . (' ' x 65536) . 'b' => 1, c => 2 };
    };
  };
};

runtests;
