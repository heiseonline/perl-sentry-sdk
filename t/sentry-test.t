use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use CGI ();
use Sentry::Options;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Transport::Memory;

{

  package My::CgiApp;
  use Sentry::Base 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  sub cgiapp_init ($self) {
    $self->param(sentry_options =>
        { dsn => 'https://key@example.com/1', release => 'app@1' });
  }

  sub setup ($self) {
    $self->run_modes(start => sub { die "Something failed\n" });
  }
}

sub run_cgi_app () {
  local $ENV{REQUEST_METHOD}      = 'GET';
  local $ENV{CGI_APP_RETURN_ONLY} = 1;
  CGI::initialize_globals();
  eval { My::CgiApp->new->run };    # dies with the error it reported
  return;
}

describe 'Sentry::Test' => sub {
  before each => sub {
    Sentry::Test->stop;
    Sentry::SDK->init;    # as if the application never initialized
    Sentry::Scope->_reset;
  };

  after all => sub {
    Sentry::Test->stop;
  };

  it 'captures for an init after it, without DSN' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->init({ release => 'app@1' });
    Sentry::SDK->capture_message('hello');

    is_deeply [map { [$_->{message}, $_->{release}] } $sentry->events->@*],
      [['hello', 'app@1']];
  };

  it 'captures for the client of an init before it, with its options' => sub {
    my $app_transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $app_transport, release => 'app@1' });
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply [
      [map { [$_->{message}, $_->{release}] } $sentry->events->@*],
      $app_transport->envelopes
      ],
      [[['hello', 'app@1']], []];
  };

  it 'captures without any init of the application' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'captures although the application turns the SDK off' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->init({ dsn => '' });
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'makes its options win over those of the application' => sub {
    my $sentry = Sentry::Test->start({ release => 'test@1' });
    Sentry::SDK->init({
      release => 'app@1', transport => 'Sentry::Transport::Memory' });
    Sentry::SDK->capture_message('hello');

    is_deeply [
      [map { $_->{release} } $sentry->events->@*],
      Sentry::SDK->get_client->transport == $sentry->transport
      ],
      [['test@1'], !!1];
  };

  it 'keeps errors and transactions apart' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $transaction
      = Sentry::SDK->start_transaction({ name => 'job', op => 'task' });
    Sentry::SDK->capture_message('first');
    Sentry::SDK->capture_exception("second\n");
    $transaction->finish;

    is_deeply [
      [
        map { $_->{message} // $_->{exception}{values}[-1]{value} }
          $sentry->events->@*
      ],
      [map { $_->{transaction} } $sentry->transactions->@*],
      $sentry->last_event->{exception}{values}[-1]{value},
      [map { [map { $_->type } $_->items->@*] } $sentry->envelopes->@*],
      ],
      [
        ['first', 'second'], ['job'],
        'second',            [['event'], ['event'], ['transaction']]
      ];
  };

  it 'shows logs, metrics, feedback and attachments' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->logger->info('Order %s placed', [42]);
    Sentry::SDK->metrics->count('order.placed', 2, { unit => 'order' });
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_attachment({ bytes => 'state', filename => 'state.txt' });
      Sentry::SDK->capture_message('failed');
    });
    Sentry::SDK->capture_feedback({ message => 'Broken' },
      { attachments => [{ bytes => 'png', filename => 'screen.png' }] });

    is_deeply [
      [map { [$_->@{qw(level body)}] } $sentry->logs->@*],
      [map { [$_->@{qw(type name value unit)}] } $sentry->metrics->@*],
      [map { $_->{contexts}{feedback}{message} } $sentry->feedback->@*],
      $sentry->attachments($sentry->last_event),
      $sentry->attachments($sentry->feedback->[0]),
      $sentry->attachments({}),
      ],
      [
        [[info    => 'Order 42 placed']],
        [[counter => 'order.placed', 2, 'order']],
        ['Broken'],
        [{
          filename     => 'state.txt',
          content_type => 'text/plain',
          bytes        => 'state'
        }],
        [{
          filename     => 'screen.png',
          content_type => 'image/png',
          bytes        => 'png'
        }],
        [],
      ];
  };

  it 'shows what was discarded' => sub {
    my $sentry = Sentry::Test->start({ before_send => sub {undef} });
    Sentry::SDK->capture_message('hello');

    is_deeply [$sentry->events, $sentry->discarded_events],
      [[], [{ reason => 'before_send', category => 'error', quantity => 1 }]];
  };

  it 'forgets what it captured on clear' => sub {
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');
    $sentry->transport->record_lost_event(before_send => 'error');
    $sentry->clear;

    is_deeply [
      $sentry->envelopes,    $sentry->events,
      $sentry->transactions, $sentry->discarded_events,
      $sentry->last_event
      ],
      [[], [], [], [], undef];
  };

  it 'keeps its callbacks over the requests of a CGI::Application' => sub {
    my $sentry = Sentry::Test->start({
      before_send =>
        sub ($event, $) { +{ $event->%*, tags => { test => 1 } } }
    });
    run_cgi_app() for 1 .. 2;

    is_deeply [map { [$_->{release}, $_->{tags}] } $sentry->events->@*],
      [(['app@1', { test => 1 }]) x 2];
  };

  it 'captures for Sentry::SDK::Auto loaded before' => sub {
    require Sentry::SDK::Auto;
    my $sentry = Sentry::Test->start;
    Sentry::SDK->capture_message('hello');

    is_deeply [map { $_->{message} } $sentry->events->@*], ['hello'];
  };

  it 'stops capturing, back to the options of the application' => sub {
    my $app_transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $app_transport });
    my $sentry = Sentry::Test->start;
    Sentry::Test->stop;
    Sentry::SDK->capture_message('hello');

    is_deeply [$sentry->events,
      [map { $_->{message} } $app_transport->events->@*]],
      [[], ['hello']];
  };

  it 'captures afresh when started again' => sub {
    my $first = Sentry::Test->start;
    Sentry::SDK->capture_message('first');
    my $second = Sentry::Test->start;
    Sentry::SDK->capture_message('second');

    is_deeply [map { [map { $_->{message} } $_->events->@*] } $first,
      $second], [['first'], ['second']];
  };
};

runtests;
