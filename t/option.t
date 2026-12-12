use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Result qw(is_result);
use Sentry::Internal::Option;
use Sentry::Internal::Type qw(CODE FLAG NON_NEGATIVE_INTEGER POSITIVE_NUMBER
  RATE STRING can_do instance_of one_of);
use Sentry::Options;
use Sentry::Result;
use Sentry::Transport::Memory;

use constant INVALID => Sentry::Internal::Option::INVALID;

# What a validator makes of each value: the value kept, or the reason
sub validated ($validator, @values) {
  return [
    map {
      my $value = $_;
      my $kept  = eval { $validator->($value) };
      defined $@ && length $@ ? $@ =~ s/\n\z//r : $kept;
    } @values
  ];
}

describe 'Sentry::Internal::Type' => sub {
  it 'validates and normalizes' => sub {
    is_deeply [
      validated(FLAG,                 'yes', 0, 'maybe'),
      validated(NON_NEGATIVE_INTEGER, '07',  -1),
      validated(POSITIVE_NUMBER,      '0.5', 0, 'inf'),
      validated(RATE,                 '1',   1.5),
      validated(STRING,               'a',   []),
      validated(CODE,                 'a'),
      ],
      [
        [!!1, !!0, 'not a boolean or flag (' . Sentry::Env::FLAG_WORDS . ')'],
        [7,   'not a non-negative integer'],
        [0.5, ('not a positive number') x 2],
        [1,   'not a number between 0 and 1'],
        ['a', 'not a string'],
        ['not a code reference'],
      ];
  };

  it 'makes validators of classes, methods and words' => sub {
    my $result = Sentry::Result->ok(1);

    is_deeply [
      validated(instance_of('Sentry::Result'), $result, {}),
      validated(can_do('is_ok', 'value'),      $result, 'Sentry::Result'),
      validated(one_of(qw(none small)),        'small', 'big'),
      ],
      [
        [$result, 'not a Sentry::Result'],
        [$result, 'not an object with the methods is_ok and value'],
        ['small', 'not one of none, small'],
      ];
  };
};

describe 'Sentry::Internal::Option' => sub {
  my $option = Sentry::Internal::Option->new(
    name      => 'sample_rate',
    validator => RATE,
    env       => !!1,
    default   => 1,
    topic     => 'Errors',
  );

  it 'parses values into a result' => sub {
    is_result [map { $option->parse($_) } '0.5', 'often'],
      [
        Sentry::Result->ok(0.5),
        Sentry::Result->fail(INVALID, 'not a number between 0 and 1'),
      ];
  };

  it 'reads its environment variable, empty as unset' => sub {
    my @read;
    for my $value ('0.25', '') {
      local $ENV{SENTRY_SAMPLE_RATE} = $value;
      push @read, $option->from_env;
    }
    is_result \@read, [Sentry::Result->ok('0.25'), undef];
  };

  it 'tells what the SDK knows of it' => sub {
    is_deeply [
      $option->variable, $option->default_value, $option->doc,
      $option->callback, $option->is_internal
      ],
      ['SENTRY_SAMPLE_RATE', 1, 'sample_rate', !!0, !!0];
  };

  it 'refuses declarations of unknown topics' => sub {
    like dies {
      Sentry::Internal::Option->new(
        name      => 'x',
        validator => STRING,
        topic     => 'Misc'
      );
    },
      qr/\ASentry::Internal::Option: invalid argument topic, 'Misc': not one of /;
  };
};

describe 'Sentry::Options' => sub {
  it 'declares every option with a topic, but its own' => sub {
    is_deeply [map { $_->name }
      grep { !$_->topic } Sentry::Options->declarations], ['_metadata'];
  };

  it 'has defaults of options that have one only' => sub {
    is_deeply [
      Sentry::Options->default('sample_rate'),
      (dies { Sentry::Options->default('dsn') }) =~ s/ at .*//sr,
      ],
      [1, 'No default for option dsn'];
  };

  it 'derives the callbacks from the declarations' => sub {
    is_deeply [sort(Sentry::Options->callback_names)],
      [qw(before_breadcrumb before_send before_send_feedback
        before_send_log before_send_metric before_send_span traces_sampler)];
  };

  it 'gives the transport the options declared for it, those set' => sub {
    my $options = Sentry::Options->new({
      http_timeout => 1, dsn => 'https://k@example.com/1' });

    is_deeply {
      $options->transport_settings
    },
      {
        batch_flush_interval        => 5,
        http_timeout                => 1,
        send_client_reports         => !!1,
        shutdown_timeout            => 2,
        transport_compression_level => 6,
        transport_queue_size        => 100,
      };
  };

  it 'resolves the class of the transport' => sub {
    my $transport = Sentry::Transport::Memory->new;
    is_deeply [
      map { Sentry::Options->new($_)->transport_class } {},
      { transport => 'Sentry::Transport::Memory' },
      { transport => $transport }
      ],
      [
        'Sentry::Transport::Http', 'Sentry::Transport::Memory',
        'Sentry::Transport::Memory'
      ];
  };
};

runtests;
