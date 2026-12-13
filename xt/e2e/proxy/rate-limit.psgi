# Between some services and Sentry: answers the first envelope of each
# scenario with 429 and a rate limit, forwards the others to Sentry, and
# logs what each envelope held. The scenario is the first segment of the
# path of the DSN (http://key@proxy:9100/<scenario>/<project>); GET /log
# returns the log, a JSON line per envelope.
use strict;
use warnings;
use HTTP::Tiny;
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use JSON::PP;

my ($sentry) = $ENV{SENTRY_DSN} =~ m{\A(https?)://[^@/]+@([^/]+)/} or
  die "SENTRY_DSN?\n";
$sentry = "$1://$2";

# scenario => rate limit of its first envelope
my %limit = (
  job => '12:span:key',
  worker => '12:span:key',
  logs => '60:log:key',
);
my (%limited, @log);
my $json = JSON::PP->new->canonical;
my $http = HTTP::Tiny->new(timeout => 10);

sub items {
  my ($body) = @_;
  my ($header, $rest) = split /\n/, $body, 2;
  my (@items, $offset);
  while (defined $rest && length $rest) {
    (my $item_header, $rest) = split /\n/, $rest, 2;
    my $item = $json->decode($item_header);
    my $payload;
    if (defined $item->{length}) {
      $payload = substr $rest, 0, $item->{length};
      $rest = substr $rest, $item->{length} + 1;
    } else {
      ($payload, $rest) = split /\n/, $rest, 2;
    }
    push @items, {
      type => $item->{type},
      $item->{type} eq 'client_report'
        ? (report => $json->decode($payload))
        : (),
    };
  }
  return ($json->decode($header), @items);
}

sub {
  my ($env) = @_;
  return [
    200,
    ['Content-Type' => 'application/x-ndjson'],
    [map { $json->encode($_) . "\n" } @log],
  ] if $env->{REQUEST_METHOD} eq 'GET' && $env->{PATH_INFO} eq '/log';

  my ($scenario, $path) =
    $env->{PATH_INFO} =~ m{\A/(\w+)(/api/\d+/envelope/)\z} or
    return [404, [], ["unknown path\n"]];
  $env->{'psgi.input'}->read(my $body, $env->{CONTENT_LENGTH} // 0);
  my $raw = $body;
  if (($env->{HTTP_CONTENT_ENCODING} // '') eq 'gzip') {
    gunzip(\$body => \my $plain) or die "gunzip: $GunzipError\n";
    $raw = $plain;
  }
  my ($header, @items) = items($raw);
  my $limit =
    $limit{$scenario} && !$limited{$scenario}++ ? $limit{$scenario} : undef;
  push @log, {
    scenario => $scenario,
    time => time,
    limited => $limit ? JSON::PP::true : JSON::PP::false,
    sample_rate => ($header->{trace} // {})->{sample_rate},
    items => \@items,
  };
  return [429, ['X-Sentry-Rate-Limits' => $limit, 'Retry-After' => 60], []]
    if $limit;

  my $query = $env->{QUERY_STRING} ? "?$env->{QUERY_STRING}" : '';
  my $response = $http->post("$sentry$path$query", {
    content => $body,
    headers => {
      map {
        my $value = $env->{"HTTP_\U$_" =~ s/-/_/gr};
        defined $value ? ($_ => $value) : ();
      } qw(Content-Type Content-Encoding X-Sentry-Auth User-Agent),
    },
  });
  return [
    $response->{status},
    ['Content-Type' => 'application/json'],
    [$response->{content}],
  ];
};
