use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Coro; 1 } or plan skip_all => 'Coro not installed';
}

use Coro;
use Local::Event qw(message_event);
use Local::Match qw(hex_id is_matching of_type timestamp);
use Sentry::Instrumentation::HttpClient;
use Sentry::Instrumentation::Web::Request;
use Sentry::Scope;
use Sentry::Internal::TransactionSource;
use Sentry::SDK;
use Sentry::Test;

# With the default integrations, as an application gets them
my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });

# The tag "unit" of the isolation scope in effect
sub unit () { Sentry::Scope->get_isolation_scope->tags->{unit} // 'process' }

sub set_unit ($name) {
  Sentry::Scope->get_isolation_scope->set_tag(unit => $name);
  return;
}

sub in_unit ($name, $code) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => $name);
    return $code->();
  });
}

# A response with status 502 to a request to $url
sub fail_at ($url) {
  my $http = Sentry::Instrumentation::HttpClient->new(origin => 'auto.test');
  $http->record_response(undef, $http->request(GET => $url), status => 502);
  return;
}

describe 'Sentry::Integration::Coro' => sub {
  before each => sub { $sentry->reset };

  describe 'starts coros with clones of the scopes they were created in' =>
    sub {
      my %creators = (
        async => sub ($code) {
          my $coro = async { $code->() };
          $coro->join;
        },
        'Coro->new' => sub ($code) {
          my $coro = Coro->new(sub ($arg) { $code->() }, 'argument');
          $coro->ready;
          $coro->join;
        },
        async_pool => sub ($code) {
          my $done = Coro::rouse_cb;
          async_pool { $code->(); $done->() };
          Coro::rouse_wait $done;
        },
      );

      for my $name (sort keys %creators) {
        it $name => sub {
          my @seen;
          in_unit(
            creator => sub {
              $creators{$name}->(sub {
                push @seen, unit;
                set_unit('coro');
                push @seen, unit;
              });
              push @seen, unit;
            }
          );

          is_deeply [@seen, unit], [qw(creator coro creator process)];
        };
      }
    };

  it 'keeps the scopes of coros running in turns apart' => sub {
    my @seen;
    my @coros = map {
      my $name = $_;
      async {
        set_unit($name);
        cede;
        push @seen, [$name => unit];
        in_unit(
          "$name inner" => sub {
            cede;
            push @seen, [$name => unit];
            Sentry::SDK->capture_message("$name inner");
          }
        );
        cede;
        push @seen, [$name => unit];
      }
    } qw(a b);
    in_unit(
      main => sub {
        cede for 1 .. 2;
        push @seen, [main => unit];
      }
    );
    $_->join for @coros;

    is_matching [[sort { $a->[0] cmp $b->[0] || 0 } @seen],
      $sentry->events, unit],
      [
        [
          [a    => 'a'],
          [a    => 'a inner'],
          [a    => 'a'],
          [b    => 'b'],
          [b    => 'b inner'],
          [b    => 'b'],
          [main => 'main'],
        ],
        [
          map {
            message_event(
              message => $_,
              tags    => { unit => $_ },
              modules => of_type('HASH')
            )
          } 'a inner',
          'b inner'
        ],
        'process'
      ];
  };

  it 'leaves the scopes of others in effect when a coro ends early' => sub {
    my $terminated = async { set_unit('terminated'); terminate };
    my $cancelled  = async { set_unit('cancelled');  schedule };
    cede;
    $cancelled->cancel;
    $terminated->join;

    is unit, 'process';
  };

  it 'gives a pooled coro the scopes of each run' => sub {
    my (@seen, @coros);
    for my $name (qw(first second)) {
      in_unit(
        $name => sub {
          async_pool {
            push @seen,  unit;
            push @coros, $Coro::current;
            set_unit("$name changed");
          };
          cede;
        }
      );
    }

    is_deeply [@seen, unit, $coros[1] == $coros[0]],
      [qw(first second process), !!1];
  };

  it 'runs callbacks of unblock_sub in clones of the scopes of each call' =>
    sub {
      my @seen;
      my $callback = unblock_sub {
        push @seen, unit;
        set_unit('callback');
      };
      for my $name (qw(first second)) {
        in_unit($name => sub { $callback->() });
        cede for 1 .. 2;
      }

      is_deeply [@seen, unit], [qw(first second process)];
    };

  it 'creates coros without code, for transfer' => sub {
    is ref Coro->new, 'Coro';
  };

  it 'makes spans of coros children of the span active at their creation' =>
    sub {
      my $root = Sentry::SDK->start_span({ name => 'jobs' });
      my $coro = async { Sentry::SDK->start_span({ name => 'job' })->end };
      $coro->join;
      $root->end;

      my %common = (
        trace_id        => "@{[ $root->trace_id ]}",
        status          => 'ok',
        start_timestamp => timestamp(),
        end_timestamp   => timestamp(),
        attributes      => of_type('HASH'),
      );
      is_matching $sentry->spans,
      [
        {
          %common,
          name           => 'job',
          span_id        => hex_id(16),
          parent_span_id => "@{[ $root->span_id ]}",
          is_segment     => !!0,
        },
        {
          %common,
          name       => 'jobs',
          span_id    => "@{[ $root->span_id ]}",
          is_segment => !!1,
        },
      ];
    };

  # A span forks the current scope of its coro only
  it 'keeps the active span of a coro to it across switches' => sub {
    my @seen;
    my sub seen ($who) {
      my $span = Sentry::SDK->get_current_span;
      push @seen,
        [
          $who,
          $span && $span->get_name,
          Sentry::Scope->get_current_scope->tags->{step}
        ];
    }
    my $first = async {
      my $span = Sentry::SDK->start_span({ name => 'first' });
      Sentry::Scope->get_current_scope->set_tag(step => 'first');
      cede;
      seen('first');
      $span->end;
      seen('first ended');
    };
    my $second = async { seen('second'); cede; seen('second') };
    $_->join for $first, $second;
    seen('main');

    is_deeply \@seen,
      [
        ['second',      undef,   undef],
        ['first',       'first', 'first'],
        ['first ended', undef,   undef],
        ['second',      undef,   undef],
        ['main',        undef,   undef],
      ];
  };

  # Its coros are each their own isolation scope, the request is one:
  # fanning out to a failing backend makes one event
  it 'captures a failed request once per request across its coros' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = Sentry::Instrumentation::Web::Request->begin(
        name   => 'GET /items',
        source => Sentry::Internal::TransactionSource::ROUTE
      );
      my ($first, $second) = (
        async { fail_at('https://api.example.com/items/1') },
        async { fail_at('https://api.example.com/items/2') }
      );
      $first->join;
      $second->join;
      $request->finish(200);
    });

    is_deeply [
      [map { $_->{request}{url} } $sentry->events->@*],
      $sentry->discarded_events
      ],
      [
        ['https://api.example.com/items/1'],
        [{ reason => 'event_processor', category => 'error', quantity => 1 }]
      ];
  };

  # A worker coro of a daemon, outside of any unit of work, lives long: a
  # failure once for its whole life would hide the next outage
  it 'captures every failed request of a coro outside of units of work' =>
    sub {
      my $worker = async {
        fail_at('https://api.example.com/poll');
        fail_at('https://api.example.com/poll');
      };
      $worker->join;

      is_deeply [
        [map { $_->{request}{url} } $sentry->events->@*],
        $sentry->discarded_events
      ],
      [[('https://api.example.com/poll') x 2], []];
    };

  # Coros of a job share its unit of work, as those of a request do
  it 'captures a failed request once per job across its coros' => sub {
    Sentry::Scope->with_isolation_scope(sub ($) {
      my ($first, $second) = (
        async { fail_at('https://api.example.com/items/1') },
        async { fail_at('https://api.example.com/items/2') }
      );
      $first->join;
      $second->join;
    });

    is_deeply [
      [map { $_->{request}{url} } $sentry->events->@*],
      $sentry->discarded_events
      ],
      [
        ['https://api.example.com/items/1'],
        [{ reason => 'event_processor', category => 'error', quantity => 1 }]
      ];
  };
};

runtests;
