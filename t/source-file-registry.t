use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Match qw(anything is_matching);
use Mock::Sentry::Cache;
use File::Temp qw(tempdir);
use Scalar::Util qw(refaddr);
use Sentry::DataScrubber;
use Sentry::Internal::SourceFileRegistry;

my $scrubber = Sentry::DataScrubber->new;

sub write_file($path, $bytes) {
  open my $fh, '>:raw', $path or die "$path: $!";
  print {$fh} $bytes;
  close $fh or die "$path: $!";
  return $path;
}

describe 'Sentry::Internal::SourceFileRegistry' => sub {
  my $registry;
  my $cache;

  before each => sub {
    $cache = Mock::Sentry::Cache->new;
    $registry = Sentry::Internal::SourceFileRegistry->new(cache => $cache);
  };

  describe 'get_context_lines()' => sub {
    it 'does not throw if file does not exist' => sub {
      is_deeply $registry->get_context_lines('does-not-exist', 1, 0, $scrubber),
        { pre_context => [], context_line => undef, post_context => [] };
    };

    it 'uses the context line cache even for not existing files' => sub {
      $registry->get_context_lines('does-not-exist', 1, 0, $scrubber);
      $registry->get_context_lines('does-not-exist', 1, 0, $scrubber);
      $registry->get_context_lines('does-not-exist', 1, 0, $scrubber);

      is(scalar $cache->set_calls->@*, 1);
    };

    describe 'files' => sub {
      my $dir;

      before each => sub { $dir = tempdir(CLEANUP => 1) };

      my $context_line = sub ($name, $content) {
        my $file = write_file("$dir/$name", $content);
        return $registry->get_context_lines(
          $file,
          1,
          0,
          $scrubber,
        )->{context_line};
      };

      it 'reads Perl code and templates' => sub {
        is_deeply
          [
            map { $context_line->($_, "line of $_\n") } qw(
              a.pm a.pl a.t a.cgi a.psgi a.html.ep a.tt a.tmpl A.PM
            ),
          ],
          [
            map { "line of $_" } qw(
              a.pm a.pl a.t a.cgi a.psgi a.html.ep a.tt a.tmpl A.PM
            ),
          ];
      };

      it 'reads scripts without extension only with a perl shebang' => sub {
        is_deeply
          [
            $context_line->('script', "#!/usr/bin/env perl\n"),
            $context_line->('script2', "#!/bin/sh\nperl\n"),
            $context_line->('hosts', "127.0.0.1 localhost\n"),
          ],
          ['#!/usr/bin/env perl', undef, undef];
      };

      it 'reads no other files' => sub {
        is_deeply
          [
            $context_line->('secrets.yml', "password: x\n"),
            $context_line->('.env', "#!perl\n"),
            $context_line->('id_rsa.pub', "ssh-rsa x\n"),
          ],
          [undef, undef, undef];
      };

      # Their engines read them by any name: an integration tells the
      # files they rendered, never a name code or a message made up
      it 'reads templates their engine rendered by any name' => sub {
        my $template = write_file("$dir/page.tpl", "line of page.tpl\n");
        is_deeply
          [
            $registry->get_context_lines(
              $template,
              1,
              0,
              $scrubber,
            )->{context_line},
            $registry->get_context_lines(
              $template,
              1,
              1,
              $scrubber,
            )->{context_line},
            $registry->get_context_lines(
              "$dir/missing.tpl",
              1,
              1,
              $scrubber,
            )->{context_line},
          ],
          [undef, 'line of page.tpl', undef];
      };

      it 'reads no templates above 1 MB' => sub {
        my $template = write_file("$dir/big.tpl", 'x' x 1_000_001);
        is_deeply $registry->get_context_lines($template, 1, 1, $scrubber), {
          pre_context => [],
          context_line => undef,
          post_context => [],
        };
      };

      it 'reads no files above 1 MB' => sub {
        is_deeply
          [
            $context_line->('small.pm', 'x' x 1_000_000),
            $context_line->('big.pm', 'x' x 1_000_001),
          ],
          ['x' x 1_000_000, undef];
      };

      it 'masks secrets in the lines' => sub {
        my $file = write_file(
          "$dir/secret.pm",
          qq{my \$password = 'S3cret';\nmy \$dsn = 'x';\nmy \$a = 1;\n},
        );

        is_deeply $registry->get_context_lines($file, 2, 0, $scrubber), {
          pre_context => [q{my $password = '[Filtered]';}],
          context_line => q{my $dsn = '[Filtered]';},
          post_context => ['my $a = 1;'],
        };
      };

      # Clients with other denylists scrub the source otherwise
      it 'keeps the source of each scrubber apart' => sub {
        my $file = write_file("$dir/a.pm", "abc\n");
        my $other = Sentry::DataScrubber->new(denylist => ['abc']);
        $registry->get_context_lines($file, 1, 0, $_)
          for $scrubber, $other, $scrubber;

        is_deeply [map { $_->[0] } $cache->set_calls->@*],
          [map { join "\0", $file, refaddr $_ } $scrubber, $other];
      };

      it 'tells the cache the size of the source' => sub {
        my $file = write_file("$dir/a.pm", "abc\n");
        $registry->get_context_lines($file, 1, 0, $scrubber);

        is_matching $cache->set_calls->[-1], [
          join("\0", $file, refaddr $scrubber),
          anything,
          4,
        ];
      };
    };

    describe 'decoding' => sub {
      my $dir;

      before each => sub { $dir = tempdir(CLEANUP => 1) };

      it 'decodes UTF-8 sources' => sub {
        my $file = write_file(
          "$dir/utf8.pl",
          "# 1\nmy \$s = '\xc3\xa4\xe2\x82\xac';\n",
        );

        is_deeply $registry->get_context_lines($file, 2, 0, $scrubber), {
          pre_context => ['# 1'],
          context_line => "my \$s = '\x{e4}\x{20ac}';",
          post_context => [],
        };
      };

      it 'replaces bytes of legacy encodings' => sub {
        my $file = write_file("$dir/latin1.pl", "my \$s = '\xe4';\n");

        is $registry->get_context_lines($file, 1, 0, $scrubber)->{context_line},
          "my \$s = '\x{fffd}';";
      };

      it 'removes carriage returns' => sub {
        my $file = write_file("$dir/crlf.pl", "a\r\nb\r\n");

        is_deeply $registry->get_context_lines($file, 1, 0, $scrubber), {
          pre_context => [],
          context_line => 'a',
          post_context => ['b'],
        };
      };
    };
  };
};

runtests;
