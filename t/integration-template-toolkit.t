use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Template; 1 }
    or Test::More::plan(skip_all => 'Template is not installed');
}

use CGI;
use File::Temp qw(tempdir);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Transport::Memory;

my $include_path = tempdir(CLEANUP => 1);
my %templates    = (
  'page.tt'         => '[% INCLUDE "parts/header.tt" %]<p>[% text %]</p>',
  'parts/header.tt' =>
    '<h1>[% PROCESS title %]</h1>[% BLOCK title %]Hi[% END %]',
  'broken.tt'         => '[% IF %]',
  'includes-error.tt' => 'a[% INCLUDE broken.tt %]b',
  'catches.tt'        =>
    '[% TRY %][% INCLUDE broken.tt %][% CATCH %]caught[% END %]',
  'stops.tt'    => 'a[% INCLUDE "stop-in.tt" %]b',
  'stop-in.tt'  => 'm[% INCLUDE "stop.tt" %]n',
  'variants.tt' =>
    '[% INCLUDE "parts/header.tt" + "layout.tt" %][% INCLUDE $compiled %]',
  'nests.tt'  => '[% render("parts/header.tt") %]',
  'stop.tt'   => 'x[% STOP %]y',
  'layout.tt' => '<body>[% content %]</body>',
  'empty.tt'  => '',
  'blocks.tt' => '[% BLOCK row %]<[% component.name %]>[% END %]'
    . '[% FOREACH i IN [1, 2] %][% INCLUDE row %][% END %]'
    . '[% PROCESS "lib.tt" %][% INCLUDE shared %][% INCLUDE "lib.tt/shared" %]',
  'lib.tt' => '[% BLOCK shared %]s[% END %]',
);

mkdir "$include_path/parts" or die "$include_path/parts: $!";

for my $name (keys %templates) {
  my $path = "$include_path/$name";
  open my $fh, '>', $path or die "$path: $!";
  print {$fh} $templates{$name};
  close $fh or die "$path: $!";
}

my $transport;

# The spans of the transaction as [op, description, status, parent's
# description], in the order they were started
sub spans_of ($transaction) {
  my %description_of
    = map { ($_->{span_id} => $_->{description}) } $transaction->{spans}->@*;
  $description_of{ $transaction->{contexts}{trace}{span_id} } = 'transaction';

  return [
    map { [
      $_->@{qw(op description status)},
      $description_of{ $_->{parent_span_id} }
    ] } $transaction->{spans}->@*
  ];
}

sub transactions () {
  return $transport->transactions;
}

sub recorded_spans ($code) {
  my $transaction = Sentry::Scope->get_current_scope->start_transaction(
    { name => 'GET /', op => 'http.server' });
  my @result = Sentry::Scope->with_scope(sub ($scope) {
    $scope->set_span($transaction);
    return $code->();
  });
  $transaction->finish;

  return [spans_of(transactions->[0]), @result];
}

{

  package My::TTApp;
  use Sentry::Base 'CGI::Application';

  sub setup ($self) {
    $self->tt_config(TEMPLATE_OPTIONS => { INCLUDE_PATH => $include_path });
    $self->run_modes([qw(page fails)]);
    $self->start_mode('page');
  }

  sub page  ($self) { $self->tt_process('page.tt', { text => 'body' }) }
  sub fails ($self) { $self->tt_process('includes-error.tt') }
}

sub run_app (%env) {
  local %ENV = (
    %ENV,
    CGI_APP_RETURN_ONLY => 1,
    HTTP_HOST           => 'example.com',
    REQUEST_METHOD      => 'GET',
    %env,
  );
  CGI::initialize_globals();
  return eval { My::TTApp->new->run } // $@;
}

sub tt (%config) {
  return Template->new(INCLUDE_PATH => $include_path, %config);
}

describe 'Sentry::Integration::TemplateToolkit' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    # The templates are in a temporary directory, outside of the working one
    Sentry::SDK->init({
      transport          => $transport,
      traces_sample_rate => 1,
      project_root       => '/',
    });
  };

  it 'records templates and those they include' => sub {
    my $output;

    is_deeply recorded_spans(sub {
      tt->process('page.tt', { text => 'body' }, \$output) ? 'ok' : 'failed';
      }),
      [
        [
          ['template.render', 'page.tt',         undef, 'transaction'],
          ['template.render', 'parts/header.tt', undef, 'page.tt'],
        ],
        'ok',
      ];
    is $output, '<h1>Hi</h1><p>body</p>';
  };

  it 'records the templates of the configuration' => sub {
    my $output;

    is_deeply recorded_spans(sub {
      tt(WRAPPER => 'layout.tt', PRE_PROCESS => 'parts/header.tt')
        ->process(\'inline [% 1 + 1 %]', {}, \$output);
      }),
      [
        [
          ['template.render', '<inline>',        undef, 'transaction'],
          ['template.render', 'parts/header.tt', undef, '<inline>'],
          ['template.render', 'layout.tt',       undef, '<inline>'],
        ],
        1,
      ];
    is $output, '<h1>Hi</h1><body>inline 2</body>';
  };

  it 'records template files, but no BLOCKs' => sub {
    my $output;

    is_deeply recorded_spans(sub {
      tt(EXPOSE_BLOCKS => 1)->process('blocks.tt', {}, \$output);
      }),
      [
        [
          ['template.render', 'blocks.tt', undef, 'transaction'],
          ['template.render', 'lib.tt',    undef, 'blocks.tt'],
        ],
        1,
      ];
    is $output, '<row><row>ss';
  };

  it 'records no BLOCKs of the configuration' => sub {
    my $output;

    is_deeply recorded_spans(sub {
      tt(
        BLOCKS => {
          head  => '<h1>[% 1 + 1 %]</h1>',
          frame => '<body>[% content %]</body>',
          foot  => sub {'<hr>'},
        },
        PRE_PROCESS  => 'head',
        WRAPPER      => 'frame',
        POST_PROCESS => ['foot', 'layout.tt'],
      )->process('empty.tt', {}, \$output);
      }),
      [
        [
          ['template.render', 'empty.tt',  undef, 'transaction'],
          ['template.render', 'layout.tt', undef, 'empty.tt'],
        ],
        1,
      ];
    is $output, '<h1>2</h1><body></body><hr><body></body>';
  };

  it 'records the outer template only with included_templates disabled' =>
    sub {
      Sentry::SDK->init({
        transport          => $transport,
        traces_sample_rate => 1,
        integrations       =>
        [Sentry::Integration::TemplateToolkit->new(included_templates => 0)],
      });
      my $output;

      is_deeply recorded_spans(sub {
        tt->process('page.tt', { text => 'body' }, \$output);
      }),
      [[['template.render', 'page.tt', undef, 'transaction']], 1];
      is $output, '<h1>Hi</h1><p>body</p>';
    };

  it 'marks failing templates and leaves the error to the caller' => sub {
    my $tt = tt;
    my @result;

    is_deeply recorded_spans(sub {
      @result = $tt->process('includes-error.tt', {}, \my $output);
      $tt->process('missing.tt', {}, \$output);
      return $tt->error->type;
      }),
      [
        [
          [
            'template.render', 'includes-error.tt',
            'internal_error',  'transaction'
          ],
          [
            'template.render', 'broken.tt',
            'internal_error',  'includes-error.tt'
          ],
          ['template.render', 'missing.tt', 'internal_error', 'transaction'],
        ],
        'file',
      ];
    is_deeply \@result, [undef];
  };

  it 'marks templates failing in TRY, but not the one catching' => sub {
    is_deeply recorded_spans(
      sub { tt->process('catches.tt', {}, \my $output) }),
      [
        [
          ['template.render', 'catches.tt', undef,            'transaction'],
          ['template.render', 'broken.tt',  'internal_error', 'catches.tt'],
        ],
        1,
      ];
  };

  it 'takes STOP as success' => sub {
    my $output;

    is_deeply recorded_spans(sub { tt->process('stops.tt', {}, \$output) }),
      [
        [
          ['template.render', 'stops.tt',   undef, 'transaction'],
          ['template.render', 'stop-in.tt', 'ok',  'stops.tt'],
          ['template.render', 'stop.tt',    'ok',  'stop-in.tt'],
        ],
        1,
      ];
    is $output, 'amx';
  };

  it 'records lists of templates and compiled ones' => sub {
    my $tt       = tt;
    my $compiled = $tt->context->template('layout.tt');

    is_deeply recorded_spans(sub {
      $tt->process('variants.tt', { compiled => $compiled }, \my $output);
      }),
      [
        [
          ['template.render', 'variants.tt', undef, 'transaction'],
          [
            'template.render', 'parts/header.tt, layout.tt',
            undef,             'variants.tt'
          ],
          ['template.render', 'layout.tt', undef, 'variants.tt'],
        ],
        1,
      ];
  };

  it 'records templates rendered by code called from templates' => sub {
    my $tt     = tt;
    my $render = sub ($name) {
      $tt->process($name, {}, \my $output);
      return $output;
    };
    my $output;

    is_deeply recorded_spans(sub {
      $tt->process('nests.tt', { render => $render }, \$output);
      }),
      [
        [
          ['template.render', 'nests.tt',        undef, 'transaction'],
          ['template.render', 'parts/header.tt', undef, 'nests.tt'],
        ],
        1,
      ];
    is $output, '<h1>Hi</h1>';
  };

  it 'records templates of Template::Service, also empty ones' => sub {
    is_deeply recorded_spans(sub {
      defined tt->service->process('empty.tt');
      }),
      [[['template.render', 'empty.tt', undef, 'transaction']], 1];
  };

  it 'renders as without the SDK outside of a transaction' => sub {
    my $output;

    is_deeply [tt->process('page.tt', { text => 'body' }, \$output), $output],
      [1, '<h1>Hi</h1><p>body</p>'];

    Sentry::SDK->flush;
    is_deeply [$transport->events, $transport->transactions], [[], []];
  };

  describe 'with CGI::Application::Plugin::TT' => sub {
    eval {
      require CGI::Application::Plugin::TT;

      package My::TTApp { CGI::Application::Plugin::TT->import }
      1;
    } or return;

    it 'records the templates of run modes' => sub {
      my $response = run_app();

      is_deeply [$response =~ m{(<h1>.*</p>)},
        map { spans_of($_) } transactions->@*],
        [
          '<h1>Hi</h1><p>body</p>',
          [
            ['template.render', 'page.tt',         undef, 'transaction'],
            ['template.render', 'parts/header.tt', undef, 'page.tt'],
          ],
        ];
    };

    it 'reports the error of a failing template' => sub {
      run_app(QUERY_STRING => 'rm=fails');

      my ($event) = $transport->events->@*;
      my $exception = $event->{exception}{values}[-1];

      # The run mode renders with the plugin's tt_process, which dies: the
      # templates are what tells the errors of run modes apart
      my @frames = grep { $_->{in_app} } $exception->{stacktrace}{frames}->@*;
      shift @frames
        while @frames && ($frames[0]{function} // '') ne 'My::TTApp::fails';

      is_deeply [
        $exception->@{qw(type value)},
        [
          map {
                ($_->{module} // $_->{filename}) ne $_->{filename}
              ? [$_->@{qw(module function)}]
              : [$_->@{qw(filename function lineno)}]
          } @frames
        ],
        map { spans_of($_) } transactions->@*
        ],
        [
          'Template::Exception[file]',
          "file error - parse error - broken.tt line 1: unexpected end of directive\n  [% IF %]",
          [
            ['My::TTApp',         'My::TTApp::fails'],
            ['includes-error.tt', undef, 1],
            ['broken.tt',         undef, 1],
          ],
          [
            [
              'template.render', 'includes-error.tt',
              'internal_error',  'transaction'
            ],
            [
              'template.render', 'broken.tt',
              'internal_error',  'includes-error.tt'
            ],
          ],
        ];
    };
  };
};

runtests;
