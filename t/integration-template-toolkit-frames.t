use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Match qw(is_matching string_matching);
use Local::Spec;

BEGIN {
  eval {
    require Template;
    1;
  } or Test::More::plan(skip_all => 'Template is not installed');
}

use File::Temp qw(tempdir);
use Sentry::Integration::TemplateToolkit;
use Sentry::Internal::JSON ();
use Sentry::SDK;
use Sentry::Transport::Memory;

my $include_path = tempdir(CLEANUP => 1);
my %templates = (
  'account/invoice.tt' => "Invoice\n[% shop.fail('invoice') %]\n",
  'account/orders.tt' => "Orders\n\n[% shop.fail('orders') %]\n",
  'account/report.tt' => "Report\n[% shop.report('report') %]\n",
  'secret.conf' => "password = x\n",
  'invoice.tt' => "Invoice\n\n[% shop.fail('invoice') %]\n",
  'macros.tt' =>
    "[% MACRO fail(what) BLOCK %]\n[% shop.fail(what) %]\n" . "[% END %]\n",
  'uses-macro.tt' => "[% PROCESS macros.tt %]\n[% fail('macro') %]\n",
  'mail/welcome.tpl' => "Welcome\n[% shop.fail('welcome') %]\n",
  'shop/invoice.tt' => "Invoice\n[% shop.fail('invoice') %]\n",
  'layout.tt' => "<body>\n[% INCLUDE \$page %]\n</body>\n",
  'blocks.tt' => <<'TT',
[% BLOCK row %]
[% shop.fail('row') %]
[% END %]
[% BLOCK cell %]
  [% THROW cart.empty 'no items' %]
[% END %]
[% PROCESS $block %]
TT
  'macro.tt' =>
    "[% MACRO fail(what) BLOCK %]\n[% shop.fail(what) %]\n" .
    "[% END %]\n[% fail('macro') %]\n",
  'throws.tt' => "\n[% THROW cart.empty 'no items' %]\n",
  'unknown.tt' => "[% INCLUDE missing.tt %]\n",
  'parse-error.tt' => "a\nb\n[% IF %]\n",
  'parse-end.tt' => "[% END %]\n",
);

for my $name (keys %templates) {
  my $path = "$include_path/$name";
  my ($dir) = $path =~ m{\A(.*)/};
  mkdir $dir;
  open my $fh, '>', $path or die "$path: $!";
  print {$fh} $templates{$name};
  close $fh or die "$path: $!";
}

my $transport;

{
  package My::Shop;
  sub new($class) {
    bless {}, $class;
  }
  sub fail($self, $what) {
    die "no $what\n";
  }

  # Captures an error it handles: an exception, but no Template::Exception
  sub report($self, $what) {
    eval { die { missing => $what } };
    Sentry::SDK->capture_exception($@);
    return '';
  }

  # The central render helper of an application: every template error
  # dies here
  package My::Shop::View;

  sub render($name, %vars) {
    my $tt = Template->new(
      INCLUDE_PATH => $include_path,
      %{delete $vars{config} // {}},
    );
    $tt->process($name, { shop => My::Shop->new, %vars }, \my $output) or
      die $tt->error;
    return $output;
  }
}

# The exception of the event of a render that failed
sub exception_of_render($name, %vars) {
  $transport->clear;
  eval {
    My::Shop::View::render($name, %vars);
    1;
  } or Sentry::SDK->capture_exception($@);
  return thrown_exception($transport->events->[0]);
}

# The exception of the event captured while rendering $name
sub exception_captured_in($name, %vars) {
  $transport->clear;
  My::Shop::View::render($name, %vars);
  return thrown_exception($transport->events->[0]);
}

# What Sentry groups by: the in-app frames, each by module (or file name
# without one) and function; their line numbers do not count
sub grouping_frames($exception) {
  return [
    map { [$_->{module} // $_->{filename}, $_->{function}] }
      grep { $_->{in_app} }
      $exception->{stacktrace}{frames}->@*,
  ];
}

# The in-app frames from the render helper on, templates with their line
sub frames_from_render($exception) {
  my @frames = grep { $_->{in_app} } $exception->{stacktrace}{frames}->@*;
  shift @frames
    while @frames && ($frames[0]{function} // '') ne 'My::Shop::View::render';
  return [
    map {
      ($_->{module} // $_->{filename}) ne $_->{filename}
        ? [$_->@{qw(module function)}]
        : [$_->@{qw(filename function lineno)}]
    } @frames,
  ];
}

# The frame of the template $module in the event of rendering $name
sub template_frame($name, $module) {
  my ($frame) = grep { ($_->{module} // '') eq $module } exception_of_render(
    $name,
  )->{stacktrace}{frames}->@*;
  return $frame;
}

use constant {
  RENDER => ['My::Shop::View', 'My::Shop::View::render'],
  FAIL => ['My::Shop', 'My::Shop::fail'],
  REPORT => ['My::Shop', 'My::Shop::report'],
};

describe 'Sentry::Integration::TemplateToolkit' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      dsn => 'https://key@sentry.example.com/1',
      transport => $transport,
    });
  };

  describe 'stack traces of template errors' => sub {
    it 'tell templates rendered by the same helper apart' => sub {
      my @frames = map { grouping_frames(exception_of_render($_)) }
        'account/invoice.tt',
        'account/orders.tt';
      my @outer = $frames[0]->@[0 .. $frames[0]->$#* - 3];

      is_deeply \@frames, [
        [@outer, RENDER, ['account/invoice.tt', undef], FAIL],
        [@outer, RENDER, ['account/orders.tt', undef], FAIL],
      ];
    };

    it 'name the template and line of an error in code it calls' => sub {
      my $exception = exception_of_render('account/invoice.tt');
      is_deeply [$exception->{value}, frames_from_render($exception)],
        [
          'undef error - no invoice',
          [RENDER, ['account/invoice.tt', undef, 2], FAIL],
        ];
    };

    it 'name the templates including the failing one' => sub {
      is_deeply
        frames_from_render(
          exception_of_render('layout.tt', page => 'account/orders.tt'),
        ),
        [
          RENDER,
          ['layout.tt', undef, 2],
          ['account/orders.tt', undef, 3],
          FAIL,
        ];
    };

    it 'name the BLOCK the error is in' => sub {
      is_deeply
        [
          map {
            frames_from_render(exception_of_render('blocks.tt', block => $_))
          } qw(row cell),
        ],
        [
          [RENDER, ['blocks.tt', undef, 7], ['blocks.tt', 'row', 2], FAIL],
          [RENDER, ['blocks.tt', undef, 7], ['blocks.tt', 'cell', 5]],
        ];
    };

    it 'name the template of a MACRO' => sub {
      is_deeply frames_from_render(exception_of_render('macro.tt')), [
        RENDER,
        ['macro.tt', undef, 4],
        ['macro.tt', undef, 2],
        FAIL,
      ];
    };

    it 'leave code below INCLUDE_PATH that is no template alone' => sub {
      is_deeply
        frames_from_render(
          exception_of_render('account/invoice.tt', config => {
            INCLUDE_PATH => [$include_path, 't'],
          }),
        ),
        [RENDER, ['account/invoice.tt', undef, 2], FAIL];
    };

    it 'name the template of a THROW' => sub {
      my $exception = exception_of_render('throws.tt');
      is_deeply [$exception->{value}, frames_from_render($exception)],
        ['cart.empty error - no items', [RENDER, ['throws.tt', undef, 2]]];
    };

    it 'name the template including one that is missing' => sub {
      is_deeply frames_from_render(exception_of_render('unknown.tt')), [
        RENDER,
        ['unknown.tt', undef, 1],
      ];
    };

    it 'name the template and line of a parse error' => sub {
      is_deeply
        [
          map { frames_from_render(exception_of_render($_)) }
            'parse-error.tt',
            'parse-end.tt',
        ],
        [
          [RENDER, ['parse-error.tt', undef, 3]],
          [RENDER, ['parse-end.tt', undef, 1]],
        ];
    };

    it 'name the template of templates compiled to files' => sub {
      my $compile_dir = tempdir(CLEANUP => 1);
      my @frames = map {
        frames_from_render(
          exception_of_render('account/invoice.tt', config => {
            COMPILE_DIR => $compile_dir,
          }),
        )
      } 1 .. 2;

      is_deeply \@frames, [
        map { [RENDER, ['account/invoice.tt', undef, 2], FAIL] } 1 .. 2,
      ];
    };

    # Template Toolkit's exceptions are not the only ones with templates
    # on their stack: the module of a template's frame was the package it
    # was compiled in, Template::Provider when loaded from COMPILE_DIR
    it 'name templates also in stack traces of other exceptions' => sub {
      my $compile_dir = tempdir(CLEANUP => 1);
      my $render = sub {
        frames_from_render(
          exception_captured_in('account/report.tt', config => {
            COMPILE_DIR => $compile_dir,
          }),
        );
      };
      my $compiled = $render->();
      my $loaded = $render->();

      is_deeply [$compiled, $loaded],
        [
          [RENDER, ['account/report.tt', undef, 2], REPORT],
          [RENDER, ['account/report.tt', undef, 2], REPORT],
        ];
    };

    it 'name the template of a MACRO of another one, also compiled' => sub {
      my $compile_dir = tempdir(CLEANUP => 1);
      my $render = sub {
        frames_from_render(
          exception_of_render('uses-macro.tt', config => {
            COMPILE_DIR => $compile_dir,
          }),
        );
      };
      my $compiled = $render->();
      my $loaded = $render->();

      is_deeply [$compiled, $loaded],
        [
          [RENDER, ['uses-macro.tt', undef, 2], ['macros.tt', undef, 2], FAIL],
          [RENDER, ['uses-macro.tt', undef, 2], ['macros.tt', undef, 2], FAIL],
        ];
    };

    # Named after the outermost directory, so that files of the same name
    # in a directory and one within it stay apart, whichever rendered last
    it 'name templates of nested INCLUDE_PATHs apart' => sub {
      my $nested = frames_from_render(
        exception_of_render('invoice.tt', config => {
          INCLUDE_PATH => "$include_path/account",
        }),
      );
      my $outer = frames_from_render(exception_of_render('invoice.tt'));

      is_deeply [$nested, $outer],
        [
          [RENDER, ['account/invoice.tt', undef, 2], FAIL],
          [RENDER, ['invoice.tt', undef, 3], FAIL],
        ];
    };

    it 'leave templates without FILE_INFO as they are' => sub {
      is_deeply
        frames_from_render(
          exception_of_render('account/invoice.tt', config => {
            FILE_INFO => 0,
          }),
        ),
        [RENDER, ['Template::Document', 'Template::Document::__ANON__'], FAIL];
    };

    it 'tell templates of the same file name apart' => sub {
      my @frames = map { grouping_frames(exception_of_render($_))->[-2] }
        'account/invoice.tt',
        'shop/invoice.tt';
      is_deeply \@frames, [
        ['account/invoice.tt', undef],
        ['shop/invoice.tt', undef],
      ];
    };

    it 'have in-app frames with the template as module and file name' => sub {
      is_deeply template_frame('account/invoice.tt', 'account/invoice.tt'), {
        module => 'account/invoice.tt',
        filename => 'account/invoice.tt',
        abs_path => "$include_path/account/invoice.tt",
        lineno => 2,
        in_app => Sentry::Internal::JSON::json_true,
        pre_context => ['Invoice'],
        context_line => "[% shop.fail('invoice') %]",
        post_context => [],
      };
    };

    # Template Toolkit reads templates by any name
    it 'have the source of templates of other file extensions' => sub {
      is_deeply template_frame('mail/welcome.tpl', 'mail/welcome.tpl'), {
        module => 'mail/welcome.tpl',
        filename => 'mail/welcome.tpl',
        abs_path => "$include_path/mail/welcome.tpl",
        lineno => 2,
        in_app => Sentry::Internal::JSON::json_true,
        pre_context => ['Welcome'],
        context_line => "[% shop.fail('welcome') %]",
        post_context => [],
      };
    };

    # Templates can throw any exception, also one looking like a parse
    # error of Template Toolkit: the file it names was not rendered
    it 'have no source of files named by a message by other extensions' => sub {
      my $secret = "$include_path/secret.conf";
      is_deeply
        template_frame(
          \"[% THROW file 'parse error - $secret line 1: x' %]",
          $secret,
        ),
        {
          module => $secret,
          filename => $secret,
          abs_path => $secret,
          lineno => 1,
          pre_context => [],
          context_line => undef,
          post_context => [],
          in_app => Sentry::Internal::JSON::json_true,
        };
    };

    it 'have the source of the template of a parse error' => sub {
      is_deeply template_frame('parse-error.tt', 'parse-error.tt'), {
        module => 'parse-error.tt',
        filename => 'parse-error.tt',
        abs_path => "$include_path/parse-error.tt",
        lineno => 3,
        in_app => Sentry::Internal::JSON::json_true,
        pre_context => ['a', 'b'],
        context_line => '[% IF %]',
        post_context => [],
      };
    };

    # Relative names are application code, whose local variables are
    # taken: those of the template's compiled code, without the output
    # rendered so far, which may be big and hold any data of the page
    it 'have no file for templates from text' => sub {
      is_matching template_frame(\"\n[% shop.fail('text') %]", '<inline>'), {
        module => '<inline>',
        filename => '<inline>',
        lineno => 2,
        in_app => Sentry::Internal::JSON::json_true,
        vars => {
          '$context' => string_matching(qr/\ATemplate::Context=HASH/),
          '$stash' => string_matching(qr/\ATemplate::Stash/),
          '$_tt_error' => undef,
        },
      };
    };

    it 'name templates from text inline, also for a parse error' => sub {
      is_deeply
        [
          map { frames_from_render(exception_of_render($_)) }
            \"\n[% shop.fail('text') %]",
            \"\n[% IF %]",
        ],
        [
          [RENDER, ['<inline>', undef, 2], FAIL],
          [RENDER, ['<inline>', undef, 2]],
        ];
    };

    it 'leave the arguments of Template::Exception->new as they were' => sub {
      my $exception = Template::Exception->new('only.type');
      is_deeply [$exception->type, $exception->info], ['only.type', undef];
    };

    it 'are left as they were with fix_stacktrace disabled' => sub {
      Sentry::SDK->init({
        dsn => 'https://key@sentry.example.com/1',
        transport => $transport,
        integrations => [
          Sentry::Integration::TemplateToolkit->new(fix_stacktrace => 0),
        ],
      });
      is_deeply frames_from_render(exception_of_render('account/invoice.tt')), [
        RENDER,
      ];
    };

    it 'leave errors caught in templates alone' => sub {
      is_deeply
        [
          My::Shop::View::render(
            \"[% TRY %][% shop.fail('x') %][% CATCH %]c[% END %]",
          ),
          $transport->events,
        ],
        ['c', []];
    };
  };
};

runtests;
