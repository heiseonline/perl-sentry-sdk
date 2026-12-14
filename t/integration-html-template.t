use FindBin ();
use lib "$FindBin::RealBin/lib";
use Fixture::HTMLTemplate ();
use Local::Capture qw(capture stderr_of);
use Local::Event qw(throw_frames throw_frame);
use Local::Spec;

BEGIN {
  eval {
    require HTML::Template;
    1;
  } or Test::More::plan(skip_all => 'HTML::Template is not installed');
}

use Cwd qw(getcwd);
use File::Temp qw(tempdir);
use Local::Recorded qw(recorded_spans);
use Sentry::Internal::JSON ();
use Sentry::Integration::HTMLTemplate;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Clock;

my $path = tempdir(CLEANUP => 1);
my %templates = (
  'page.tmpl' => '<TMPL_INCLUDE NAME="head.tmpl"><p><TMPL_VAR text></p>',
  'head.tmpl' => '<h1>Hi</h1>',
  'loop.tmpl' => '<TMPL_LOOP rows><TMPL_VAR n></TMPL_LOOP>',
  'calls.tmpl' => '<TMPL_VAR nested>',
  'syntax.tmpl' => "a\n<TMPL_VAR NAME=x ESCAPE=bogus>\n",
  'unmatched.tmpl' => "a\n\n</TMPL_LOOP>\n",
  'unclosed.tmpl' => "<TMPL_IF x>\n",
  'includes.tmpl' => "a\n<TMPL_INCLUDE NAME=\"unmatched.tmpl\">\n",
  'secret.conf' => "password = x\n",

  # Its error message names the file its text names
  'forged.tmpl' =>
    qq{<TMPL_LOOP NAME="a at $path/secret.conf : line 1.">} .
    qq{</TMPL_LOOP><TMPL_VAR NAME="a at $path/secret.conf : line 1.">},
);

for my $name (keys %templates) {
  open my $fh, '>', "$path/$name" or die "$path/$name: $!";
  print {$fh} $templates{$name};
  close $fh or die "$path/$name: $!";
}

my $sentry;

sub template(@options) {
  return HTML::Template->new(path => [$path], @options);
}

# The central render helper of an application: every template error dies
# here
package My::View {
  sub render(@options) {
    return HTML::Template->new(path => [$path], @options)->output;
  }
}

# The in-app frames from the render helper on, templates with their line
sub frames_of_render(@options) {
  $sentry->clear;
  eval {
    My::View::render(@options);
    1;
  } or Sentry::SDK->capture_exception($@);
  my @frames = grep { $_->{in_app} } throw_frames($sentry->last_event)->@*;
  shift @frames
    while @frames && ($frames[0]{function} // '') ne 'My::View::render';
  return [
    map {
      ($_->{module} // $_->{filename}) ne $_->{filename}
        ? [$_->@{qw(module function)}]
        : [$_->@{qw(filename function lineno)}]
    } @frames,
  ];
}

# The innermost frame, which is the template's
sub template_frame_of_render(@options) {
  $sentry->clear;
  eval {
    My::View::render(@options);
    1;
  } or Sentry::SDK->capture_exception($@);
  return throw_frame($sentry->last_event);
}

use constant RENDER => ['My::View', 'My::View::render'];

describe 'Sentry::Integration::HTMLTemplate' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({
      traces_sample_rate => 1,
      template_span_min_duration_ms => 0,
    });
  };

  it 'records parsing and rendering, named after the file' => sub {
    is_deeply
      recorded_spans(sub {
        my $template = template(filename => 'page.tmpl');
        $template->param(text => 'body');
        return $template->output;
      }),
      [
        [
          [
            'template.parse',
            'page.tmpl',
            'ok',
            'auto.template.html_template',
            'root',
          ],
          [
            'template.render',
            'page.tmpl',
            'ok',
            'auto.template.html_template',
            'root',
          ],
        ],
        '<h1>Hi</h1><p>body</p>',
      ];
  };

  it 'names templates from text inline, whatever case the options have' => sub {
    is_deeply
      recorded_spans(sub {
        template(ScalarRef => \'<TMPL_VAR x>')->output;
        template(FILENAME => 'head.tmpl')->output;
        return;
      })->[0],
      [
        map {
          (
            ['template.parse', $_, 'ok', 'auto.template.html_template', 'root'],
            [
              'template.render',
              $_,
              'ok',
              'auto.template.html_template',
              'root',
            ],
          )
        } '<inline>', 'head.tmpl',
      ];
  };

  it 'counts the spans it starts none of outside of a span' => sub {
    template(filename => 'head.tmpl')->output;

    is_deeply $sentry->discarded_events, [
      { reason => 'no_parent_span', category => 'span', quantity => 2 },
    ];
  };

  it 'gives the rows of a loop no spans' => sub {
    my $template = template(filename => 'loop.tmpl');
    $template->param(rows => [map { { n => $_ } } 1 .. 3]);

    is_deeply recorded_spans(sub { $template->output }), [
      [
        [
          'template.render',
          'loop.tmpl',
          'ok',
          'auto.template.html_template',
          'root',
        ],
      ],
      '123',
    ];
  };

  # In the order they end: children before their parent
  it 'makes spans of code called while rendering children of the template' => sub {
    my $template = template(filename => 'calls.tmpl');
    $template->param(nested => sub {
      template(filename => 'head.tmpl')->output;
    });

    is_deeply
      [
        map { [$_->@[1, 4]] } recorded_spans(sub {
          $template->output;
        })->[0]->@*,
      ],
      [
        ['head.tmpl', 'calls.tmpl'],
        ['head.tmpl', 'calls.tmpl'],
        ['calls.tmpl', 'root'],
      ];
  };

  # Templates rendered by code called while rendering are included
  it 'leaves out quick templates rendered inside another one' => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $clock = Sentry::Test::Clock->freeze;
    on_finish(sub { $clock->unfreeze });
    my $slow = template(filename => 'calls.tmpl');
    $slow->param(nested => sub {
      $clock->advance(0.002);
      'slow';
    });
    my $page = template(filename => 'calls.tmpl');
    $page->param(nested => sub {
      template(filename => 'head.tmpl')->output . $slow->output;
    });

    is_deeply
      [recorded_spans(sub { $page->output }), $sentry->discarded_events],
      [
        [
          [
            [
              'template.render',
              'calls.tmpl',
              'ok',
              'auto.template.html_template',
              'calls.tmpl',
            ],
            [
              'template.render',
              'calls.tmpl',
              'ok',
              'auto.template.html_template',
              'root',
            ],
          ],
          '<h1>Hi</h1>slow',
        ],

        # Of head.tmpl; the others were parsed outside of any span
        [
          { reason => 'ignored', category => 'span', quantity => 2 },
          { reason => 'no_parent_span', category => 'span', quantity => 2 },
        ],
      ];
  };

  it 'marks a failing template and leaves the error unchanged' => sub {
    my $error = eval {
      template(filename => 'missing.tmpl');
      1;
    }
      ? undef
      : $@;

    # HTML::Template confesses: the stack trace includes the SDK's frames
    like $error,
      qr/\AHTML::Template->new\(\) : Cannot open included file missing\.tmpl : file not found\. at \Q$INC{'HTML\/Template.pm'}\E line \d+\.\n/;
    is_deeply
      recorded_spans(sub {
        eval { template(filename => 'missing.tmpl') };
        return;
      })->[0],
      [
        [
          'template.parse',
          'missing.tmpl',
          'error',
          'auto.template.html_template',
          'root',
        ],
      ];
  };

  it 'keeps the croak location of output' => sub {
    my $template = template(filename => 'head.tmpl');
    my $error = eval {
      Fixture::HTMLTemplate::output_odd($template);
      1;
    }
      ? undef
      : $@;

    like $error,
      qr/odd number of parameters to output\(\)! at \Q$INC{'Fixture\/HTMLTemplate.pm'}\E line 9\.\n/;
  };

  describe 'stack traces of errors in templates' => sub {
    it 'name the template and the line HTML::Template tells' => sub {
      is_deeply
        [
          map { frames_of_render(filename => $_) } qw(
            syntax.tmpl unmatched.tmpl unclosed.tmpl
          ),
        ],
        [
          [RENDER, ['syntax.tmpl', undef, 2]],
          [RENDER, ['unmatched.tmpl', undef, 3]],
          [RENDER, ['unclosed.tmpl', undef, undef]],
        ];
    };

    it 'have the source of the template file around the line' => sub {
      is_deeply template_frame_of_render(filename => 'syntax.tmpl'), {
        in_app => Sentry::Internal::JSON::json_true,
        abs_path => "$path/syntax.tmpl",
        filename => 'syntax.tmpl',
        module => 'syntax.tmpl',
        lineno => 2,
        pre_context => ['a'],
        context_line => '<TMPL_VAR NAME=x ESCAPE=bogus>',
        post_context => [],
      };
    };

    # Line 0 showed the last line of a file named like the template in the
    # working directory
    it 'have no line and no source where HTML::Template tells none' => sub {
      my $cwd = getcwd;
      chdir $path or die $!;
      my $frame = template_frame_of_render(filename => 'unclosed.tmpl');
      chdir $cwd or die $!;

      is_deeply $frame, {
        in_app => Sentry::Internal::JSON::json_true,
        filename => 'unclosed.tmpl',
        module => 'unclosed.tmpl',
      };
    };

    # HTML::Template's messages may contain text of the template
    it 'have no source of files named by a message by other extensions' => sub {
      is_deeply
        template_frame_of_render(
          filename => 'forged.tmpl',
          case_sensitive => 1,
        ),
        {
          in_app => Sentry::Internal::JSON::json_true,
          abs_path => "$path/secret.conf",
          filename => 'secret.conf',
          module => 'secret.conf',
          lineno => 1,
          pre_context => [],
          context_line => undef,
          post_context => [],
        };
    };

    it 'name the included template the error is in' => sub {
      is_deeply frames_of_render(filename => 'includes.tmpl'), [
        RENDER,
        ['unmatched.tmpl', undef, 3],
      ];
    };

    it 'name templates from text inline' => sub {
      is_deeply frames_of_render(scalarref => \'</TMPL_IF>'), [
        RENDER,
        ['<inline>', undef, 1],
      ];
    };

    it 'leave errors of filters of the application to their code' => sub {
      my $frames = frames_of_render(filename => 'syntax.tmpl', filter => sub {
        die "filter failed\n";
      });
      is_deeply [grep { $_->[0] =~ /\.tmpl\z/ } $frames->@*], [];
    };

    it 'are left as they were with fix_stacktrace disabled' => sub {
      $sentry = Sentry::Test->start({
        integrations => [
          Sentry::Integration::HTMLTemplate->new(fix_stacktrace => 0),
        ],
      });
      is_deeply frames_of_render(filename => 'syntax.tmpl'), [RENDER];
    };

    it 'leave the error unchanged' => sub {
      my $error = eval {
        My::View::render(filename => 'syntax.tmpl');
        1;
      }
        ? undef
        : $@;

      like $error,
        qr/\AHTML::Template->new\(\) : Syntax error in <TMPL_\*> tag at \Q$path\E\/syntax\.tmpl : 2\. at /;
    };
  };

  it 'parses as without the SDK if the SDK fails' => sub {
    my $stderr;
    my $recorded = recorded_spans(sub {
      my $template;
      {
        no warnings qw(once redefine);
        local *Sentry::Integration::HTMLTemplate::instrumentation = sub (@) {
          die "SDK broken\n";
        };
        $stderr = stderr_of { $template = template(filename => 'page.tmpl') };
      }
      $template->param(text => 'body');
      return $template->output;
    });

    is_deeply [$recorded, $stderr],
      [
        [
          [
            [
              'template.render',
              'page.tmpl',
              'ok',
              'auto.template.html_template',
              'root',
            ],
          ],
          '<h1>Hi</h1><p>body</p>',
        ],
        "[Sentry] ERROR: Sentry::SDK failed: SDK broken\n",
      ];
  };

  it 'renders as without the SDK outside of a transaction' => sub {
    my $template = template(filename => 'page.tmpl');
    $template->param(text => 'x');

    is_deeply [$template->output, scalar $sentry->envelopes->@*],
      ['<h1>Hi</h1><p>x</p>', 0];
  };
};

# A program whose template fails to parse and which catches nothing: the
# die handler captures the error while it is thrown, which must already
# have the frame of the template (see the escape hatch of new)
describe 'A syntax error in a template ending the program' => sub {
  it 'is captured with the frame of the template' => sub {
    my ($stdout) = capture {
      system $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-MLocal::EventsAtExit',
        '-e',
        'use HTML::Template; HTML::Template->new(filename => shift)',
        "$path/syntax.tmpl";
    };
    my ($event) = map { Sentry::Internal::JSON::decode_json($_) }
      grep { /\A\{/ }
      split /\n/, $stdout;

    is_deeply [map { $_->{frame} } $event->{exceptions}->@*], [':2'];
  };
};

runtests;
