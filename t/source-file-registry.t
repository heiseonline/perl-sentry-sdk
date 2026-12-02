# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Mock::Sentry::Cache;
use Mojo::File qw(tempdir);
use Sentry::SourceFileRegistry;
use Test::Exception;

# Mojo::File->spurt is deprecated in recent Mojolicious, spew missing in old
sub write_file ($path, $bytes) {
  open my $fh, '>:raw', $path or die "$path: $!";
  print {$fh} $bytes;
  close $fh or die "$path: $!";
  return $path;
}

describe 'Sentry::SourceFileRegistry' => sub {
  my $registry;
  my $cache;

  before each => sub {
    $cache    = Mock::Sentry::Cache->new;
    $registry = Sentry::SourceFileRegistry->new(_cache => $cache);
  };

  describe 'get_context_lines()' => sub {
    it 'does not throw if file does not exist' => sub {
      is_deeply $registry->get_context_lines('does-not-exist', 1),
        { pre_context => [], context_line => undef, post_context => [] };
    };

    it 'uses the context line cache even for not existing files' => sub {
      $registry->get_context_lines('does-not-exist', 1);
      $registry->get_context_lines('does-not-exist', 1);
      $registry->get_context_lines('does-not-exist', 1);

      is(scalar $cache->set_calls->@*, 1);
    };

    describe 'files' => sub {
      my $dir;

      before each => sub { $dir = tempdir };

      my $context_line = sub ($name, $content) {
        my $file = write_file("$dir/$name", $content);
        return $registry->get_context_lines($file, 1)->{context_line};
      };

      it 'reads Perl code and templates' => sub {
        is_deeply [map { $context_line->($_, "line of $_\n") }
            qw(a.pm a.pl a.t a.cgi a.psgi a.html.ep a.tt a.tmpl A.PM)],
          [map {"line of $_"}
            qw(a.pm a.pl a.t a.cgi a.psgi a.html.ep a.tt a.tmpl A.PM)];
      };

      it 'reads scripts without extension only with a perl shebang' => sub {
        is_deeply [
          $context_line->('script',  "#!/usr/bin/env perl\n"),
          $context_line->('script2', "#!/bin/sh\nperl\n"),
          $context_line->('hosts',   "127.0.0.1 localhost\n"),
          ],
          ['#!/usr/bin/env perl', undef, undef];
      };

      it 'reads no other files' => sub {
        is_deeply [
          $context_line->('secrets.yml', "password: x\n"),
          $context_line->('.env',        "#!perl\n"),
          $context_line->('id_rsa.pub',  "ssh-rsa x\n"),
          ],
          [undef, undef, undef];
      };

      it 'reads no files above 1 MB' => sub {
        is_deeply [
          $context_line->('small.pm', 'x' x 1_000_000),
          $context_line->('big.pm',   'x' x 1_000_001),
          ],
          ['x' x 1_000_000, undef];
      };

      it 'tells the cache the size of the source' => sub {
        my $file = write_file("$dir/a.pm", "abc\n");
        $registry->get_context_lines($file, 1);

        is_deeply $cache->_sizes, { $file => 4 };
      };
    };

    describe 'decoding' => sub {
      my $dir;

      before each => sub { $dir = tempdir };

      it 'decodes UTF-8 sources' => sub {
        my $file = write_file("$dir/utf8.pl",
          "# 1\nmy \$s = '\xc3\xa4\xe2\x82\xac';\n");

        is_deeply $registry->get_context_lines($file, 2),
          {
            pre_context  => ['# 1'],
            context_line => "my \$s = '\x{e4}\x{20ac}';",
            post_context => [],
          };
      };

      it 'replaces bytes of legacy encodings' => sub {
        my $file = write_file("$dir/latin1.pl", "my \$s = '\xe4';\n");

        is $registry->get_context_lines($file, 1)->{context_line},
          "my \$s = '\x{fffd}';";
      };

      it 'removes carriage returns' => sub {
        my $file = write_file("$dir/crlf.pl", "a\r\nb\r\n");

        is_deeply $registry->get_context_lines($file, 1),
          { pre_context => [], context_line => 'a', post_context => ['b'] };
      };
    };
  };
};

runtests;

