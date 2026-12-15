use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

BEGIN {
  eval {
    require Template;
    1;
  } or Test::More::plan(skip_all => 'Template is not installed');
}

use CGI;
use File::Temp qw(tempdir);
use List::Util qw(first);
use Local::Recorded qw(sent_spans start_root_span);
use Sentry::SDK;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

my $include_path = tempdir(CLEANUP => 1);
my %templates = (
  'page.tt' => '[% INCLUDE "parts/header.tt" %]<p>[% text %]</p>',
  'parts/header.tt' => '<h1>[% PROCESS title %]</h1>[% BLOCK title %]Hi[% END %]',
  'broken.tt' => '[% IF %]',
  'includes-error.tt' => 'a[% INCLUDE broken.tt %]b',
  'catches.tt' => '[% TRY %][% INCLUDE broken.tt %][% CATCH %]caught[% END %]',
  'stops.tt' => 'a[% INCLUDE "stop-in.tt" %]b',
  'stop-in.tt' => 'm[% INCLUDE "stop.tt" %]n',
  'variants.tt' => '[% INCLUDE "parts/header.tt" + "layout.tt" %][% INCLUDE $compiled %]',
  'nests.tt' => '[% render("parts/header.tt") %]',
  'stop.tt' => 'x[% STOP %]y',
  'layout.tt' => '<body>[% content %]</body>',
  'empty.tt' => '',
  'blocks.tt' =>
    '[% BLOCK row %]<[% component.name %]>[% END %]' .
    '[% FOREACH i IN [1, 2] %][% INCLUDE row %][% END %]' .
    '[% PROCESS "lib.tt" %][% INCLUDE shared %][% INCLUDE "lib.tt/shared" %]',
  'lib.tt' => '[% BLOCK shared %]s[% END %]',
  'rows.tt' =>
    '[% BLOCK row %]r[% END %][% INCLUDE row %][% INCLUDE row %]' .
    '[% INCLUDE row.tt %]',
  'includes.tt' =>
    '[% INCLUDE empty.tt %][% INCLUDE row.tt %]' .
    '[% INCLUDE slow.tt %][% INCLUDE busy.tt %][% INCLUDE reports.tt %]' .
    '[% TRY %][% INCLUDE broken.tt %][% CATCH %]caught[% END %]',
  'row.tt' => '[% INCLUDE empty.tt %]',
  'slow.tt' => '[% wait %]',
  'busy.tt' => '[% work %]',
  'reports.tt' => '[% report %]',
);

mkdir "$include_path/parts" or die "$include_path/parts: $!";

for my $name (keys %templates) {
  my $path = "$include_path/$name";
  open my $fh, '>', $path or die "$path: $!";
  print {$fh} $templates{$name};
  close $fh or die "$path: $!";
}

my $transport;

# The spans under $root (a sent span) as [op, name, status, origin,
# parent's name], parents before their children, siblings in the order they
# ended (as they started, one after another); the root is called "root"
sub spans_of($root, $spans = sent_spans()) {
  my %name_of = ($root->{span_id} => 'root');
  my @ordered;
  my $visit;
  $visit = sub ($parent_id) {
    for my $span (
      grep { ($_->{parent_span_id} // '') eq $parent_id } $spans->@*,
    ) {
      $name_of{$span->{span_id}} = $span->{name};
      push @ordered, [
        $span->{attributes}{'sentry.op'},
        $span->{name},
        $span->{status},
        $span->{attributes}{'sentry.origin'},
        $name_of{$parent_id},
      ];
      $visit->($span->{span_id});
    }
  };
  $visit->($root->{span_id});
  return \@ordered;
}

# Runs $code in a root span: the spans it recorded (see spans_of), then
# what $code returned
sub recorded_spans($code) {
  my $root = start_root_span();
  my @result = $code->();
  $root->end;
  my $spans = sent_spans();
  my $sent = first { $_->{span_id} eq "@{[ $root->span_id ]}" } $spans->@*;
  return [spans_of($sent, $spans), @result];
}

# The root spans sent
sub root_spans() {
  my $spans = sent_spans();
  return map { spans_of($_, $spans) } grep { $_->{is_segment} } $spans->@*;
}

# The span of rendering $template, as spans_of() has it
sub rendered($template, $status, $parent) {
  return [
    'template.render',
    $template,
    $status,
    'auto.template.template_toolkit',
    $parent,
  ];
}

{
  package My::TTApp;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup($self) {
    $self->tt_config(TEMPLATE_OPTIONS => { INCLUDE_PATH => $include_path });
    $self->run_modes([qw(page fails)]);
    $self->start_mode('page');
  }

  sub page($self) {
    $self->tt_process('page.tt', { text => 'body' });
  }
  sub fails($self) {
    $self->tt_process('includes-error.tt');
  }
}

sub run_app(%env) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST => 'example.com',
    REQUEST_METHOD => 'GET',
    %env,
  );
  CGI::initialize_globals();
  return eval { My::TTApp->new->run } // $@;
}

sub tt(%config) {
  return Template->new(INCLUDE_PATH => $include_path, %config);
}

describe 'Sentry::Integration::TemplateToolkit' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      transport => $transport,
      traces_sample_rate => 1,
      template_span_min_duration_ms => 0,
    });
  };

  # Each partial of a list rendered per row would be a span telling nothing
  it 'leaves out quick includes without spans of their own' => sub {
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
    my $clock = Sentry::Test::Clock->freeze;
    on_finish(sub { $clock->unfreeze });
    my %variables = (
      wait => sub {
        $clock->advance(0.002);
        '';
      },
      work => sub {
        Sentry::SDK->start_span({ name => 'query' })->end;
        '';
      },
      report => sub {
        Sentry::SDK->capture_message('odd row');
        '';
      },
    );

    is_deeply
      [
        recorded_spans(sub {
          tt->process('includes.tt', \%variables, \my $output);
        }),
        $transport->discarded_events,
      ],
      [
        [
          [
            rendered('includes.tt', 'ok', 'root'),
            rendered('slow.tt', 'ok', 'includes.tt'),
            rendered('busy.tt', 'ok', 'includes.tt'),
            [undef, 'query', 'ok', 'manual', 'busy.tt'],
            rendered('reports.tt', 'ok', 'includes.tt'),
            rendered('broken.tt', 'error', 'includes.tt'),
          ],
          1,
        ],

        # empty.tt twice, and row.tt, empty once empty.tt is left out
        [{ reason => 'ignored', category => 'span', quantity => 3 }],
      ];
  };

  it 'records templates and those they include' => sub {
    my $output;

    is_deeply
      recorded_spans(sub {
        tt->process('page.tt', { text => 'body' }, \$output) ? 'ok' : 'failed';
      }),
      [
        [
          rendered('page.tt', 'ok', 'root'),
          rendered('parts/header.tt', 'ok', 'page.tt'),
        ],
        'ok',
      ];
    is $output, '<h1>Hi</h1><p>body</p>';
  };

  it 'records the templates of the configuration' => sub {
    my $output;

    is_deeply
      recorded_spans(sub {
        tt(WRAPPER => 'layout.tt', PRE_PROCESS => 'parts/header.tt')->process(
          \'inline [% 1 + 1 %]',
          {},
          \$output,
        );
      }),
      [
        [
          rendered('<inline>', 'ok', 'root'),
          rendered('parts/header.tt', 'ok', '<inline>'),
          rendered('layout.tt', 'ok', '<inline>'),
        ],
        1,
      ];
    is $output, '<h1>Hi</h1><body>inline 2</body>';
  };

  it 'records template files, but no BLOCKs' => sub {
    my $output;

    is_deeply
      recorded_spans(sub {
        tt(EXPOSE_BLOCKS => 1)->process('blocks.tt', {}, \$output);
      }),
      [
        [
          rendered('blocks.tt', 'ok', 'root'),
          rendered('lib.tt', 'ok', 'blocks.tt'),
        ],
        1,
      ];
    is $output, '<row><row>ss';
  };

  it 'records no BLOCKs of the configuration' => sub {
    my $output;

    is_deeply
      recorded_spans(sub {
        tt(
          BLOCKS => {
            head => '<h1>[% 1 + 1 %]</h1>',
            frame => '<body>[% content %]</body>',
            foot => sub { '<hr>' },
          },
          PRE_PROCESS => 'head',
          WRAPPER => 'frame',
          POST_PROCESS => ['foot', 'layout.tt'],
        )->process('empty.tt', {}, \$output);
      }),
      [
        [
          rendered('empty.tt', 'ok', 'root'),
          rendered('layout.tt', 'ok', 'empty.tt'),
        ],
        1,
      ];
    is $output, '<h1>2</h1><body></body><hr><body></body>';
  };

  it 'records the outer template only with included_templates disabled' => sub {
    Sentry::SDK->init({
      transport => $transport,
      traces_sample_rate => 1,
      integrations => [
        Sentry::Integration::TemplateToolkit->new(included_templates => 0),
      ],
    });
    my $output;

    is_deeply
      recorded_spans(sub {
        tt->process('page.tt', { text => 'body' }, \$output);
      }),
      [[rendered('page.tt', 'ok', 'root')], 1];
    is $output, '<h1>Hi</h1><p>body</p>';
  };

  it 'marks failing templates and leaves the error to the caller' => sub {
    my $tt = tt;
    my @result;

    is_deeply
      recorded_spans(sub {
        @result = $tt->process('includes-error.tt', {}, \my $output);
        $tt->process('missing.tt', {}, \$output);
        return $tt->error->type;
      }),
      [
        [
          rendered('includes-error.tt', 'error', 'root'),
          rendered('broken.tt', 'error', 'includes-error.tt'),
          rendered('missing.tt', 'error', 'root'),
        ],
        'file',
      ];
    is_deeply \@result, [undef];
  };

  it 'marks templates failing in TRY, but not the one catching' => sub {
    is_deeply
      recorded_spans(sub { tt->process('catches.tt', {}, \my $output) }),
      [
        [
          rendered('catches.tt', 'ok', 'root'),
          rendered('broken.tt', 'error', 'catches.tt'),
        ],
        1,
      ];
  };

  it 'takes STOP as success' => sub {
    my $output;

    is_deeply recorded_spans(sub { tt->process('stops.tt', {}, \$output) }), [
      [
        rendered('stops.tt', 'ok', 'root'),
        rendered('stop-in.tt', 'ok', 'stops.tt'),
        rendered('stop.tt', 'ok', 'stop-in.tt'),
      ],
      1,
    ];
    is $output, 'amx';
  };

  it 'records lists of templates and compiled ones' => sub {
    my $tt = tt;
    my $compiled = $tt->context->template('layout.tt');

    is_deeply
      recorded_spans(sub {
        $tt->process('variants.tt', { compiled => $compiled }, \my $output);
      }),
      [
        [
          rendered('variants.tt', 'ok', 'root'),
          rendered('parts/header.tt, layout.tt', 'ok', 'variants.tt'),
          rendered('layout.tt', 'ok', 'variants.tt'),
        ],
        1,
      ];
  };

  it 'records templates rendered by code called from templates' => sub {
    my $tt = tt;
    my $render = sub ($name) {
      $tt->process($name, {}, \my $output);
      return $output;
    };
    my $output;

    is_deeply
      recorded_spans(sub {
        $tt->process('nests.tt', { render => $render }, \$output);
      }),
      [
        [
          rendered('nests.tt', 'ok', 'root'),
          rendered('parts/header.tt', 'ok', 'nests.tt'),
        ],
        1,
      ];
    is $output, '<h1>Hi</h1>';
  };

  it 'records templates of Template::Service, also empty ones' => sub {
    is_deeply recorded_spans(sub { defined tt->service->process('empty.tt') }),
      [[rendered('empty.tt', 'ok', 'root')], 1];
  };

  it 'renders as without the SDK outside of a span' => sub {
    my $output;

    is_deeply [tt->process('page.tt', { text => 'body' }, \$output), $output],
      [1, '<h1>Hi</h1><p>body</p>'];

    Sentry::SDK->flush;
    is_deeply [$transport->events, $transport->spans], [[], []];
  };

  # BLOCKs are what pages include by the thousand: the SDK finds them where
  # Template Toolkit does first, without looking them up itself
  it 'looks up BLOCKs no more than Template Toolkit does' => sub {
    my $lookups = 0;
    my $template = \&Template::Context::template;
    no warnings 'redefine'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *Template::Context::template = sub {
      $lookups++ if ($_[1] // '') eq 'row';
      goto &$template;
    };
    my @lookups;
    my $render = sub {
      $lookups = 0;
      tt->process('rows.tt', {}, \my $output);
      push @lookups, [$lookups, $output];
    };

    $render->();
    recorded_spans($render);
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 0 });
    my $root = start_root_span();
    $render->();
    $root->end;

    is_deeply \@lookups, [([2, 'rr']) x 3];
  };

  it 'asks a context looking up templates itself what an include is' => sub {
    {
      package My::TTContext;
      use Sentry::Internal::Base 'Template::Context';

      # The partial "row" is a file here, whatever BLOCKs say
      sub template($self, $name) {
        return $self->SUPER::template($name eq 'row' ? 'row.tt' : $name);
      }
    }
    my $output;

    is_deeply
      recorded_spans(sub {
        tt(
          CONTEXT => My::TTContext->new(INCLUDE_PATH => $include_path),
        )->process('rows.tt', {}, \$output);
      }),
      [
        [
          rendered('rows.tt', 'ok', 'root'),
          rendered('row.tt', 'ok', 'rows.tt'),
          rendered('empty.tt', 'ok', 'row.tt'),
          rendered('row.tt', 'ok', 'rows.tt'),
          rendered('empty.tt', 'ok', 'row.tt'),
          rendered('row.tt', 'ok', 'rows.tt'),
          rendered('empty.tt', 'ok', 'row.tt'),
        ],
        1,
      ];
    is $output, '';
  };

  # https://develop.sentry.dev/sdk/telemetry/spans/#client-reports: a span
  # lost for want of a parent is one the template would have had
  it 'counts template files rendered outside of a span, but no BLOCKs' => sub {
    my $output;
    tt(BLOCKS => { head => '<h1>' }, PRE_PROCESS => 'head')->process(
      'rows.tt',
      {},
      \$output,
    );
    Sentry::SDK->flush;

    is_deeply [$output, $transport->discarded_events],
      [
        # rows.tt, row.tt and the empty.tt it includes
        '<h1>rr',
        [{ reason => 'no_parent_span', category => 'span', quantity => 3 }],
      ];
  };

  # Spans of templates would carry nothing but the trace of the root
  it 'renders in a trace sampled out in the scope of the caller, counting the templates' => sub {
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 0 });
    my $root = start_root_span();
    my $outer = Sentry::SDK->get_current_scope;
    my @scopes;
    my $output;
    tt(EXPOSE_BLOCKS => 1)->process('blocks.tt', {}, \$output);
    tt->process(
      'nests.tt',
      {
        render => sub ($name) {
          push @scopes, Sentry::SDK->get_current_scope;
          tt->process($name, {}, \my $nested);
          $nested;
        },
      },
      \$output,
    );
    $root->end;
    Sentry::SDK->flush;

    is_deeply
      [
        scalar(grep { $_ != $outer } @scopes),
        scalar @scopes,
        $transport->spans,
        $transport->discarded_events,
      ],
      [
        0,
        1,
        [],

        # The root; blocks.tt and lib.tt, but none of the BLOCKs; nests.tt
        # and the template it renders
        [{ reason => 'sample_rate', category => 'span', quantity => 5 }],
      ];
  };

  describe 'with CGI::Application::Plugin::TT' => sub {
    eval {
      require CGI::Application::Plugin::TT;

      package My::TTApp {
        CGI::Application::Plugin::TT->import;
      }
      1;
    } or return;

    it 'records the templates of run modes' => sub {
      my $response = run_app();

      is_deeply [$response =~ m{(<h1>.*</p>)}, root_spans()],
        [
          '<h1>Hi</h1><p>body</p>',
          [
            rendered('page.tt', 'ok', 'root'),
            rendered('parts/header.tt', 'ok', 'page.tt'),
          ],
        ];
    };

    it 'reports the error of a failing template' => sub {
      run_app(QUERY_STRING => 'rm=fails');

      my ($event) = $transport->events->@*;
      my $exception = thrown_exception($event);

      # The run mode renders with the plugin's tt_process, which dies: the
      # templates are what tells the errors of run modes apart
      my @frames = grep { $_->{in_app} } $exception->{stacktrace}{frames}->@*;
      shift @frames
        while @frames && ($frames[0]{function} // '') ne 'My::TTApp::fails';

      is_deeply
        [
          $exception->@{qw(type value)},
          [
            map {
              ($_->{module} // $_->{filename}) ne $_->{filename}
                ? [$_->@{qw(module function)}]
                : [$_->@{qw(filename function lineno)}]
            } @frames,
          ],
          root_spans(),
        ],
        [
          'Template::Exception[file]',
          "file error - parse error - broken.tt line 1: unexpected end of directive\n  [% IF %]",
          [
            ['My::TTApp', 'My::TTApp::fails'],
            ['includes-error.tt', undef, 1],
            ['broken.tt', undef, 1],
          ],
          [
            rendered('includes-error.tt', 'error', 'root'),
            rendered('broken.tt', 'error', 'includes-error.tt'),
          ],
        ];
    };
  };
};

runtests;
