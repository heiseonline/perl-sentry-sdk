use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The regexes of the SDK parse what applications and peers send, so a
# backtracking one would take quadratic time on crafted input. These guards
# count the regex engine's steps; they are in a file of their own because
# the SDK's modules are compiled for counting here (see Local::LinearWork).
use Local::LinearWork qw(linear_ok load_sdk regex_work);
use Test2::API qw(intercept);

BEGIN {
  load_sdk(qw(
    Sentry::DataScrubber Sentry::Internal::Exception
    Sentry::Instrumentation::Db::Sql Sentry::Instrumentation::Web::RequestData
    Sentry::Integration::DBI Sentry::Internal::Tracing::Baggage
    Sentry::Internal::Transport::RateLimits
    Sentry::Internal::Transport::Response Sentry::Internal::Text
  ));
}

describe 'Local::LinearWork' => sub {
  use re qw(Debug EXECUTE); # for the regexes of this group

  # The results of the assertions linear_ok makes, without reporting them
  my $results = sub ($code_for, $size) {
    my $events = intercept { linear_ok($code_for, $size, 'linear') };
    return [
      map { $_->causes_fail ? 'fails' : 'passes' }
        grep { $_->isa('Test2::Event::Ok') }
        $events->@*,
    ];
  };

  # Splitting at ";" with the spaces around it, as the cookie parser once
  # did: the spaces before a ";" are tried from each of them
  my $split_cookies = sub ($separator) {
    return sub ($size) {
      my $header = 'a' . (' ' x $size) . 'b=1;c=2';
      sub { my @cookies = split $separator, $header };
    };
  };

  it 'passes code doing linear work' => sub {
    is_deeply $results->($split_cookies->(qr/[ ]?;/), 256), ['passes'];
  };

  it 'fails code doing quadratic work' => sub {
    is_deeply $results->($split_cookies->(qr/\s*;\s*/), 256), ['fails'];
  };

  it 'counts the steps of the SDK' => sub {
    my $work = regex_work(sub { Sentry::Internal::Text::trim('  x  ') });
    ok $work > 0;
  };
};

describe 'Sentry::DataScrubber' => sub {
  it 'scrubs text in linear time' => sub {
    for my $text_of (
      sub ($size) { 'a' x $size },
      sub ($size) { ('a+' x $size) . ':/' },
      sub ($size) { 'Bearer' . (' ' x $size) },
      sub ($size) { ('bearer ' x $size) },
      sub ($size) { '-----BEGIN ' . ('A' x $size) },
      sub ($size) { '-----BEGIN ' . ('PRIVATE KEY ' x $size) },
      sub ($size) {
        "-----BEGIN PRIVATE KEY-----\n-----END " . ('PRIVATE KEY ' x $size);
      },
      sub ($size) { 'https://example.com/?a=1' . (')' x $size) . 'x' },
      sub ($size) { 'dbi:Pg:' . ('a=b;' x $size) },
      sub ($size) { 'Bearer ' . ('a' x $size) },
      sub ($size) { '-----BEGIN PRIVATE KEY-----' x $size },
      sub ($size) { "-----BEGIN PRIVATE KEY-----\n" . ('-----END A' x $size) },
      sub ($size) { 'https://' . ('@' x $size) },
      sub ($size) { 'Basic ' . ('A' x $size) },
    ) {
      linear_ok(
        sub ($size) {
          my $scrubber = Sentry::DataScrubber->new;
          my $text = $text_of->($size);
          sub { $scrubber->text($text) };
        },
        128,
        substr($text_of->(3), 0, 40),
      );
    }
  };

  it 'scrubs source code in linear time' => sub {
    for my $code_of (
      sub ($size) { 'a-' x $size },
      sub ($size) { 'password=q(' x $size },
      sub ($size) { q{token='\'} x $size },
      sub ($size) { q{a="b='c=q(} x $size },
      sub ($size) { 'x' . (' ' x $size) . '=' },
    ) {
      linear_ok(
        sub ($size) {
          my $scrubber = Sentry::DataScrubber->new;
          my $code = $code_of->($size);
          sub { $scrubber->source_code($code) };
        },
        128,
        substr($code_of->(3), 0, 40),
      );
    }
  };
};

describe 'Sentry::Internal::Exception' => sub {
  it 'finds the value of a message in linear time' => sub {
    for my $message_of (
      sub ($size) { ' at' x $size . ' line 1' x $size . ".\n" },
      sub ($size) { 'x' x $size . " line 1.\n" },
      sub ($size) { 'x' . ' at (' x $size . ') at' x $size . " line 1.\n" },
      sub ($size) { 'x at' . ')' x $size . " line 1.\n" },
      sub ($size) { 'x at )' . '(a)' x $size . " line 1.\n" },
      sub ($size) { 'x at )' . '((a))' x $size . " line 1.\n" },
    ) {
      linear_ok(
        sub ($size) {
          my $message = $message_of->($size);
          sub { Sentry::Internal::Exception->new(thrown => $message)->value };
        },
        128,
        substr($message_of->(3), 0, 40),
      );
    }
  };
};

describe 'Sentry::Instrumentation::Db::Sql' => sub {
  it 'parameterizes SQL in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $sql =
          'SELECT ' .
          join(', ', map { qq{'a\\'$_', 1.5, "x" /* c */} } 1 .. $size) .
          q{ 'unterminated \\};

        # Statements parsed once are not parsed again
        my $run = 0;
        return sub {
          Sentry::Instrumentation::Db::Sql::parameterize_sql(
            $sql . $run++,
            'mysql',
          );
        };
      },
      128,
    );
  };

  it 'parameterizes SQLite in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $sql =
          'UPDATE "t" SET ' .
          join(', ', map { qq{"c$_" = "v$_", "t"."d" = 'x'} } 1 .. $size) .
          ' WHERE "id" = "unterminated';
        my $run = 0;
        return sub {
          Sentry::Instrumentation::Db::Sql::parameterize_sql(
            $sql . $run++,
            'sqlite',
          );
        };
      },
      128,
    );
  };
};

describe 'Sentry::Instrumentation::Db::Sql tables' => sub {
  it 'finds tables in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $sql =
          'SELECT * FROM ' .
          join(', ', map { "t$_ x$_" } 1 .. $size) .
          ' WHERE ' .
          join(' AND ', map { "a$_ IN (SELECT b FROM u$_)" } 1 .. $size);
        return sub { Sentry::Instrumentation::Db::Sql::sql_tables($sql) };
      },
      20,
    );
  };
};

describe 'Sentry::Instrumentation::Web::RequestData' => sub {
  it 'parses cookies in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $header = 'a' . (' ' x $size) . 'b=1;c=2';
        sub {
          Sentry::Instrumentation::Web::RequestData->parse_cookies($header);
        };
      },
      128,
    );
  };
};

describe 'Sentry::Integration::DBI' => sub {
  it 'reads the data source in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $source =
          'dbname=x' . (' ' x $size) . 'y host=db' . (' ' x $size) . 'z';
        sub { Sentry::Integration::DBI->handle_data({ Name => $source }) };
      },
      128,
    );
  };
};

describe 'Sentry::Internal::Tracing::Baggage' => sub {
  it 'parses members in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $member = 'sentry-a=x' . (' ' x $size) . 'y';
        sub { Sentry::Internal::Tracing::Baggage::sentry_entries($member) };
      },
      128,
    );
  };
};

describe 'Sentry::Internal::Transport::RateLimits' => sub {
  it 'reads entries in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $limits = Sentry::Internal::Transport::RateLimits->new;
        my $response = Sentry::Internal::Transport::Response->new(
          status => 200,
          rate_limits => '10:error:' . (' ' x $size) . 'x',
        );
        sub { $limits->update($response) };
      },
      128,
    );
  };
};

describe 'Sentry::Internal::Text' => sub {
  it 'trims in linear time' => sub {
    linear_ok(
      sub ($size) {
        my $string = ' x' . (' ' x $size) . 'y ';
        sub { Sentry::Internal::Text::trim($string) };
      },
      128,
    );
  };
};

runtests;
