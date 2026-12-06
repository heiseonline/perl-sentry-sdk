use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime qw(linear_ok);
use Test2::API        qw(intercept);

# The results of the assertions linear_ok makes, without reporting them
sub results ($code_for, $size) {
  my $events = intercept { linear_ok($code_for, $size, 'linear') };
  return [map { $_->causes_fail ? 'fails' : 'passes' }
    grep { $_->isa('Test2::Event::Ok') } $events->@*];
}

# Splitting at ";" with the spaces around it, as Sentry::Instrumentation::Web::RequestData
# once did: the spaces before a ";" are tried from each of them
sub split_cookies ($separator) {
  return sub ($size) {
    my $header = 'a' . (' ' x $size) . 'b=1;c=2';
    sub { my @cookies = split $separator, $header }
  };
}

describe 'Local::LinearTime' => sub {
  it 'passes code taking linear time' => sub {
    is_deeply results(split_cookies(qr/;/), 1024), ['passes'];
  };

  it 'fails code taking quadratic time' => sub {
    is_deeply results(split_cookies(qr/\s*;\s*/), 512), ['fails'];
  };
};

runtests;
