use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::SoapLite ();
use Local::HttpServer;
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::LwpUserAgent;
use Sentry::Integration::SoapLite;
use Sentry::Scope;
use Sentry::Transport::Memory;

plan skip_all => 'SOAP::Lite not installed' if !eval {
  require SOAP::Lite;
  1;
};

# The proxy of the developer's machine must not get in the way
delete @ENV{qw(
  http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
), qw(no_proxy NO_PROXY)};

sub soap_response($status, $body) {
  my $xml =
    '<?xml version="1.0" encoding="UTF-8"?>' .
    '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">' .
    "<soap:Body>$body</soap:Body></soap:Envelope>";
  return (
    "HTTP/1.1 $status\r\nContent-Type: text/xml; charset=utf-8\r\n" .
    'Content-Length: ' .
    length($xml) .
    "\r\nConnection: close\r\n\r\n$xml"
  );
}

use constant RESULT => soap_response(
  '200 OK',
  '<getQuoteResponse xmlns="urn:Quotes"><result>42</result></getQuoteResponse>',
);
use constant FAULT => soap_response(
  '500 Internal Server Error',
  '<soap:Fault><faultcode>soap:Server</faultcode>' .
    '<faultstring>no such symbol</faultstring></soap:Fault>',
);

# Spans as [op, name, attributes, status, origin, [children]], in the
# order they ended
sub tree($span, $spans = sent_spans()) {
  my $id = "@{[ ref $span ? $span->span_id : $span ]}";
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        $_->{attributes}{'sentry.origin'},
        tree($_->{span_id}, $spans),
      ]
    }
      grep { ($_->{parent_span_id} // '') eq $id }
      $spans->@*,
  ];
}

describe 'Sentry::Integration::SoapLite' => sub {
  my $span;

  before each => sub {
    fresh_scopes();
    my @integrations = map { $_->new } qw(
      Sentry::Integration::SoapLite Sentry::Integration::LwpUserAgent
    );
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        integrations => \@integrations,
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $_->setup_once for @integrations;

    $span = start_root_span();
  };

  my $soap = sub ($server) {
    my $endpoint = $server->url('/soap?token=abc');
    $endpoint =~ s{://}{://user:secret@};
    return SOAP::Lite->uri('urn:Quotes')->proxy($endpoint);
  };

  it 'records a call with the HTTP request as child' => sub {
    my $server = Local::HttpServer->start(RESULT);

    my $result = $soap->($server)->getQuote('ACME')->result;
    $server->requests;

    my $url = $server->url('/soap');
    is_deeply [$result, tree($span)],
      [
        42,
        [
          [
            'rpc',
            'getQuote',
            {
              'rpc.system.name' => 'soap',
              'rpc.method' => 'getQuote',
              'url.full' => "$url?token=[Filtered]",
            },
            'ok',
            'auto.rpc.soap_lite',
            [
              [
                'http.client',
                "POST $url",
                {
                  'url.full' => "$url?token=[Filtered]",
                  'server.address' => '127.0.0.1',
                  'server.port' => $server->port,
                  'http.query' => '?token=[Filtered]',
                  'http.request.method' => 'POST',
                  'http.response.status_code' => 200,
                  'sentry.status_code' => '200',
                  'http.response.body.size' => length(
                    RESULT =~ s/.*\r\n\r\n//sr
                  ),
                },
                'ok',
                'auto.http.lwp_useragent',
                [],
              ],
            ],
          ],
        ],
      ];
  };

  it 'records a fault as internal error and returns it unchanged' => sub {
    my $server = Local::HttpServer->start(FAULT);

    my $som = $soap->($server)->call(SOAP::Data->name('getQuote'), 'ACME');
    $server->requests;

    is_deeply [$som->faultstring, map { $_->[1], $_->[3] } tree($span)->@*],
      ['no such symbol', 'getQuote', 'error'];
  };

  it 'croaks on transport errors at the caller, as without the SDK' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n",
    );

    my $error = eval {
      Fixture::SoapLite::get_quote($soap->($server));
      1;
    }
      ? undef
      : $@;
    $server->requests;

    is_deeply [$error, map { $_->[3] } tree($span)->@*],
      ["503 Unavailable at $INC{'Fixture/SoapLite.pm'} line 9.\n", 'error'];
  };

  it 'records nothing outside a span' => sub {
    Sentry::Scope->get_current_scope->set_span(undef);
    my $server = Local::HttpServer->start(RESULT);

    is $soap->($server)->getQuote('ACME')->result, 42;
    $server->requests;
    is_deeply tree($span), [];
  };
};

runtests;
