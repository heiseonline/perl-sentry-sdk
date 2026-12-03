use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LineServer;
use Sentry::Client;
use Sentry::Integration::MIMELite;
use Sentry::Integration::NetSMTP;
use Sentry::Scope;
use Sentry::Tracing::Span;

plan skip_all => 'MIME::Lite not installed' if !eval { require MIME::Lite; 1 };

sub breadcrumbs () {
  return [
    map {
      my %crumb = %$_;
      delete $crumb{timestamp};
      \%crumb;
    } Sentry::Scope->get_isolation_scope->breadcrumbs->@*
  ];
}

# Spans as [op, description, status, [children]]
sub tree ($span) {
  return [map { [$_->op, $_->description, $_->status, tree($_)] }
      $span->spans->@*];
}

describe 'Sentry::Integration::MIMELite' => sub {
  my ($span, $message);

  before each => sub {
    Sentry::Scope->_reset;
    my @integrations = map { $_->new }
      qw(Sentry::Integration::MIMELite Sentry::Integration::NetSMTP);
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => { integrations => \@integrations }));
    $_->setup_once(sub { }) for @integrations;

    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
    $message = MIME::Lite->new(
      From    => 'alice@example.com',
      To      => 'bob@example.com',
      Subject => 'Hi',
      Data    => "secret body\n",
    );
  };

  it 'records a message as span and breadcrumb' => sub {
    my @sent = ($message->send(sub => sub (@) {1}),
      $message->send(sub => sub (@) {0}));

    is_deeply [\@sent, tree($span), breadcrumbs()],
      [
        [1, 0],
        [
          ['mail.send', 'sub', 'ok',             []],
          ['mail.send', 'sub', 'internal_error', []]
        ],
        [
          { category => 'mail', message => 'sent by sub' },
          { category => 'mail', message => 'sent by sub', level => 'error' }
        ]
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
      }
    );

    my $sent = $message->send(smtp => '127.0.0.1', Port => $server->port);

    my ($send) = tree($span)->@*;
    is_deeply [$sent, [$send->@[0 .. 2]], [map { $_->[1] } $send->[3]->@*]],
      [
        1,
        ['mail.send', 'smtp', 'ok'],
        [qw(connect mail recipient data dataend quit)]
      ];
  };

  it 'croaks at the caller, as without the SDK' => sub {
    my $line  = __LINE__ + 1;
    my $error = eval { $message->send(sendmail => ''); 1 } ? undef : $@;

    is $error, "No sendmail command available at ${\ __FILE__} line $line.\n";
  };
};

runtests;
