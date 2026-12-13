use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LineServer;
use Local::Options qw(with_options);
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Net::SMTP;
use Sentry::Client;
use Sentry::Integration::NetSMTP;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# Just enough SMTP for the client; rejects recipients named "reject"
sub smtp_server() {
  return Local::LineServer->start(
    "220 fake ESMTP\r\n",
    sub ($line, $client, $state) {
      if ($state->{data}) {
        return '' if $line ne ".\r\n";
        $state->{data} = 0;
        return "250 Queued\r\n";
      }
      my ($command, $argument) = $line =~ /\A(\w+) ?([^\r\n]*)/;
      $command = uc $command;

      return "250-fake\r\n250 8BITMIME\r\n" if $command eq 'EHLO';
      return "250 OK\r\n" if $command eq 'MAIL' || $command eq 'RSET';
      return $argument =~ /reject/ ? "550 No such user\r\n" : "250 OK\r\n"
        if $command eq 'RCPT';
      if ($command eq 'DATA') {
        $state->{data} = 1;
        return "354 Go ahead\r\n";
      }
      if ($command eq 'QUIT') {
        print {$client} "221 Bye\r\n";
        return undef;
      }
      return "502 Not implemented\r\n";
    },
  );
}

# The spans of a span, in the order they ended (sequential siblings: as
# they started)
sub children($span, $spans = sent_spans()) {
  my $id = "@{[ ref $span ? $span->span_id : $span ]}";
  return grep { ($_->{parent_span_id} // '') eq $id } $spans->@*;
}

# Spans as [name, status, [children]]
sub tree($span, $spans = sent_spans()) {
  return [
    map { [$_->{name}, $_->{status}, tree($_->{span_id}, $spans)] } children(
      $span,
      $spans,
    ),
  ];
}

# Spans as [op, name, attributes, status, origin]
sub described(@spans) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        $_->{attributes}{'sentry.origin'},
      ]
    } @spans,
  ];
}

describe 'Sentry::Integration::NetSMTP' => sub {
  my $clock;
  my ($server, $span, $server_data);

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    my $integration = Sentry::Integration::NetSMTP->new;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        integrations => [$integration],
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $integration->setup_once;

    $span = start_root_span();
    $server = smtp_server();
    $server_data = {
      'server.address' => '127.0.0.1',
      'server.port' => $server->port,
    };
  };

  after each => sub { $clock->unfreeze };

  my $connect = sub () {
    return Net::SMTP->new('127.0.0.1', Port => $server->port);
  };

  my $send = sub (@recipients) {
    my $smtp = $connect->();
    return [
      $smtp->mail('alice@example.com'),
      $smtp->to(@recipients),
      $smtp->data("Subject: Hi\n\nsecret body\n"),
      $smtp->quit,
    ];
  };

  it 'records a message as spans, without addresses or body' => sub {
    my $results = $send->('bob@example.com');

    is_deeply
      [
        $results,
        [map { [$_->@[0 .. 2, 4]] } described(children($span))->@*],
        tree($span),
        breadcrumbs(),
      ],
      [
        [1, 1, 1, 1],
        [
          map { ['smtp.client', $_, $server_data, 'auto.smtp.net_smtp'] } qw(
            connect mail to data quit
          ),
        ],
        [
          ['connect', 'ok', [['hello', 'ok', []]]],
          ['mail', 'ok', []],
          ['to', 'ok', []],
          ['data', 'ok', [['dataend', 'ok', []]]],
          ['quit', 'ok', []],
        ],
        [
          map {
            {
              timestamp => EPOCH,
              category => 'smtp',
              message => $_,
              data => $server_data,
            }
          } qw(connect dataend),
        ],
      ];
  };

  it 'records the addresses with send_default_pii' => sub {
    with_options(Sentry::Scope->get_client, send_default_pii => 1);

    $send->('bob@example.com', 'carol@example.com', { SkipBad => 1 });

    is_deeply [map { $_->{name} } (children($span))[1, 2]],
      ['mail alice@example.com', 'to bob@example.com carol@example.com'];
  };

  it 'records a rejected recipient as failure' => sub {
    my $results = $send->('reject@example.com');

    is_deeply [$results->[1], tree($span)->[2]], ['0', ['to', 'error', []]];
  };
};

runtests;
