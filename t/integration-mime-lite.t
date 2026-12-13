use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::MIMELite ();
use Local::LineServer;
use Local::Recorded qw(breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::MIMELite;
use Sentry::Integration::NetSMTP;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

plan skip_all => 'MIME::Lite not installed' if !eval {
  require MIME::Lite;
  1;
};

# The spans sent below $parent_id as [op, name, status, [children]], in
# the order they ended
sub tree($parent_id, $spans = sent_spans()) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        $_->{status},
        tree($_->{span_id}, $spans),
      ]
    }
      grep { ($_->{parent_span_id} // '') eq $parent_id }
      $spans->@*,
  ];
}

describe 'Sentry::Integration::MIMELite' => sub {
  my $clock;
  my ($span, $message);

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    my @integrations = map { $_->new } qw(
      Sentry::Integration::MIMELite Sentry::Integration::NetSMTP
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
    $message = MIME::Lite->new(
      From => 'alice@example.com',
      To => 'bob@example.com',
      Subject => 'Hi',
      Data => "secret body\n",
    );
  };

  after each => sub { $clock->unfreeze };

  it 'records a message as span and breadcrumb' => sub {
    my @sent = (
      $message->send(sub => sub (@) { 1 }),
      $message->send(sub => sub (@) { 0 }),
    );

    is_deeply [\@sent, tree($span->span_id), breadcrumbs()],
      [
        [1, 0],
        [['mail.send', 'sub', 'ok', []], ['mail.send', 'sub', 'error', []]],
        [
          { timestamp => EPOCH, category => 'mail', message => 'sent by sub' },
          {
            timestamp => EPOCH,
            category => 'mail',
            message => 'sent by sub',
            level => 'error',
          },
        ],
      ];
  };

  it 'records the SMTP commands as children' => sub {
    my $server = Local::LineServer->start(
      "220 fake ESMTP\r\n",
      sub ($line, $client, $state) {
        if ($state->{data}) {
          return '' if $line ne ".\r\n";
          $state->{data} = 0;
          return "250 Queued\r\n";
        }
        return "250 OK\r\n" if $line !~ /\A(?:DATA|QUIT)/;
        $state->{data} = $line =~ /\ADATA/ or return undef;
        return "354 Go ahead\r\n";
      },
    );

    my $sent = $message->send(smtp => '127.0.0.1', Port => $server->port);

    my ($send) = tree($span->span_id)->@*;
    is_deeply [$sent, [$send->@[0 .. 2]], [map { $_->[1] } $send->[3]->@*]],
      [
        1,
        ['mail.send', 'smtp', 'ok'],
        [qw(connect mail recipient data dataend quit)],
      ];
  };

  it 'croaks at the caller, as without the SDK' => sub {
    my $error = eval {
      Fixture::MIMELite::send_without_sendmail($message);
      1;
    }
      ? undef
      : $@;

    is $error,
      'No sendmail command available at' .
        " $INC{'Fixture/MIMELite.pm'} line 9.\n";
  };
};

runtests;
