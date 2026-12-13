use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;
use Local::Scopes qw(fresh_scopes);

use File::Temp qw(tempdir);
use Local::Mock qw(stub);
use Mojo::Exception;
use Mojo::Template;
use Mojolicious;
use File::Spec ();
use Fixture::MojoTemplate ();
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Internal::Exception;
use Sentry::Internal::JSON qw(decode_json encode_json json_true);
use Sentry::Scope;
use Sentry::Integration::MojoTemplate;
use Sentry::Internal::Stacktrace;
use Sentry::Internal::Stacktrace::Origin;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Process ();

my $template_dir = tempdir(CLEANUP => 1);
my %templates = (
  'page.html.ep' => 'page <%= 1 + 1 %>',
  'a/index.html.ep' => qq{a\n% die "a failed\\n";\n},
  'b/index.html.ep' => qq{b\n\n% die "b failed\\n";\n},
  'layouts/shop.html.ep' => qq{<main>\n<%= include 'a/index' %>\n</main>\n},
  'live/stack.html.ep' => qq{a\n% main::take_stack();\n},
  'broken.html.ep' => qq{a\n% my \$x = ;\nb\n},
  'list.html.ep' => qq{<%= include 'item' %><%= include 'slow' %>},
  'item.html.ep' => 'i',
  'slow.html.ep' => qq{% main::wait_a_bit();\ns},
);

for my $name (keys %templates) {
  mkdir "$template_dir/$1" if $name =~ m{\A(.+)/};
  open my $fh, '>', "$template_dir/$name" or die $!;
  print {$fh} $templates{$name};
  close $fh or die $!;
}

my $Clock;

sub wait_a_bit {
  $Clock->advance(0.002);
}
my $STACK;

my $origin = Sentry::Internal::Stacktrace::Origin->new;

# The frames of templates as sent, of frames in caller() layout
sub template_frames($caller_frames) {
  my $frames = Sentry::Internal::Stacktrace->new(
    origin => $origin,
    caller_frames => $caller_frames,
  )->frames;
  return [
    grep { ($_->{module} // '') =~ /\.html\.ep\z/ }
      map { decode_json(encode_json($_)) }
      $frames->@*,
  ];
}

sub take_stack {
  $STACK = Sentry::Internal::Stacktrace->from_caller->caller_frames;
}

# The spans sent of a root span as hashes of description (name), op, data
# (attributes of the integration), status and timestamp (end)
sub children($root) {
  return [
    map {
      {
        description => $_->{name},
        op => $_->{attributes}{'sentry.op'},
        data => attributes_of($_),
        status => $_->{status},
        timestamp => $_->{end_timestamp},
      }
    }
      grep { ($_->{parent_span_id} // '') eq $root->span_id }
      sent_spans()->@*,
  ];
}

# The spans of what the renderer renders, as [description, compiled], and
# the output
sub rendered_by_app(@renderings) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->renderer->paths([$template_dir])->classes(['main']);
  my $c = $app->build_controller;

  my $span = start_root_span();
  my @output = map {
    my $o = eval { $c->render_to_string(@$_) };
    $o // $@;
  } @renderings;

  return [
    [map { [$_->{description}, $_->{data}{compiled}] } children($span)->@*],
    \@output,
  ];
}

# The frames of templates in the stack trace of the error a render returns,
# as sent
sub template_frames_of_render(@rendering) {
  my (undef, $outputs) = rendered_by_app(@rendering)->@*;
  return template_frames(
    Sentry::Internal::Exception->new(thrown => $outputs->[0])->caller_frames,
  );
}

describe 'Sentry::Integration::MojoTemplate' => sub {
  my $integration;

  # A client using an instance configured by %args. The wrappers are
  # installed once; each call asks the client for its instance.
  my $use_integration = sub (%args) {
    $integration = Sentry::Integration::MojoTemplate->new(
      tracing => 1,
      fix_stacktrace => 1,
      %args,
    );
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        integrations => [$integration],
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );
  };

  before each => sub {
    fresh_scopes();
    $use_integration->();
    $integration->setup_once;
  };

  after each => sub { Sentry::Internal::Process->reset_for_tests };

  # A partial per row of a list would make a span per row telling nothing
  it 'leaves out quick templates included by another one' => sub {
    $Clock = Sentry::Test::Clock->freeze;
    on_finish(sub { $Clock->unfreeze });

    my (undef, $output) = rendered_by_app(['list'])->@*;
    my %name_of = map { ($_->{span_id} => $_->{name}) } sent_spans()->@*;

    is_deeply
      [
        [
          map { [$_->{name}, $name_of{$_->{parent_span_id}}] }
            grep { ($_->{attributes}{'sentry.op'} // '') eq 'template.render' }
            sent_spans()->@*,
        ],
        $output,
        Sentry::Internal::Client::Cores->current->transport->discarded_events,
      ],
      [
        # The root span is not sent: it has not ended
        [['slow.html.ep', 'list.html.ep'], ['list.html.ep', undef]],
        ["i\ns\n\n"],
        [{ reason => 'ignored', category => 'span', quantity => 1 }],
      ];
  };

  it 'creates a span when rendering template' => sub {
    my $scope = Sentry::Scope->get_current_scope;
    my $span = start_root_span();

    my $mt = Mojo::Template->new(name => 'tmpl foo');
    $mt->render('foo');

    is scalar children($span)->@*, 1;
    my %tmpl_span = children($span)->[0]->%*;
    is $tmpl_span{description}, 'tmpl foo';
    is $tmpl_span{op}, 'template.render';
    is_deeply $tmpl_span{data}, { compiled => 'no' };
  };

  it 'records templates of the renderer by name, also cached ones' => sub {
    is_deeply
      rendered_by_app(
        (['page', format => 'html']) x 2,
        (['order', format => 'html']) x 2,
        (['inline' => '<%= 3 %>']) x 2,
      ),
      [
        [
          ['page.html.ep', 'no'],
          ['page.html.ep', 'yes'],
          ['order.html.ep', 'no'],
          ['order.html.ep', 'yes'],
          ['<inline>', 'no'],
          ['<inline>', 'yes'],
        ],
        ["page 2\n", "page 2\n", "order 4\n", "order 4\n", "3\n", "3\n"],
      ];
  };

  it 'fixes the stack frames of cached templates too' => sub {
    my ($spans, $exceptions) =
      rendered_by_app((['fails', format => 'html']) x 2)->@*;

    is_deeply
      [
        $spans,
        map {
          [map { $_->{module} } template_frames($_->frames)->@*]
        } @$exceptions,
      ],
      [
        [['fails.html.ep', 'no'], ['fails.html.ep', 'yes']],
        ['fails.html.ep'],
        ['fails.html.ep'],
      ];
  };

  # Sentry groups frames without module by the base name of the file:
  # a/index.html.ep and b/index.html.ep were one
  it 'names template frames by the template, with the source of its file' => sub {
    is_deeply
      [
        map { template_frames_of_render([$_, format => 'html']) } qw(
          a/index b/index
        ),
      ],
      [
        [
          {
            in_app => json_true,
            module => 'a/index.html.ep',
            filename => 'a/index.html.ep',
            abs_path => "$template_dir/a/index.html.ep",
            lineno => 2,
            pre_context => ['a'],
            context_line => '% die "a failed\n";',
            post_context => [],
          },
        ],
        [
          {
            in_app => json_true,
            module => 'b/index.html.ep',
            filename => 'b/index.html.ep',
            abs_path => "$template_dir/b/index.html.ep",
            lineno => 3,
            pre_context => ['b', ''],
            context_line => '% die "b failed\n";',
            post_context => [],
          },
        ],
      ];
  };

  it 'names the file of each template on the way to the error' => sub {
    is_deeply
      [
        map {
          [$_->@{qw(module abs_path lineno context_line)}]
        } template_frames_of_render(['layouts/shop', format => 'html'])->@*,
      ],
      [
        [
          'layouts/shop.html.ep',
          "$template_dir/layouts/shop.html.ep",
          2,
          q{<%= include 'a/index' %>},
        ],
        [
          'a/index.html.ep',
          "$template_dir/a/index.html.ep",
          2,
          '% die "a failed\n";',
        ],
      ];
  };

  # They belong to the application: the SDK names templates in its own
  # copies only
  it 'leaves the frames of the exception as Mojo::Template made them' => sub {
    my (undef, $outputs) = rendered_by_app(['a/index', format => 'html'])->@*;
    is_deeply
      [
        map { [$_->[0] =~ s/[0-9a-f]{32}\z/<md5>/r, $_->[1]] }
          grep { $_->[1] =~ /index/ }
          $outputs->[0]->frames->@*,
      ],
      [['Mojo::Template::Sandbox::<md5>', 'template a/index.html.ep']];
  };

  # E.g. attach_stacktrace or the query source of a database span: the
  # namespace contains a value that differs in every process
  it 'names templates in stacks taken while template code runs' => sub {
    rendered_by_app(['live/stack', format => 'html']);
    my @frames = map {
      decode_json(encode_json($_))
    } Sentry::Internal::Stacktrace->new(
      origin => $origin,
      caller_frames => $STACK,
    )->frames->@*;

    is_deeply
      [
        [grep { ($_->{module} // '') =~ /\.html\.ep\z/ } @frames],
        [
          grep { /Sandbox/ }
            map { $_->{module} // (), $_->{function} // () }
            @frames,
        ],
      ],
      [
        [
          {
            in_app => json_true,
            module => 'live/stack.html.ep',
            filename => 'live/stack.html.ep',
            abs_path => "$template_dir/live/stack.html.ep",
            lineno => 2,
            pre_context => ['a'],
            context_line => '% main::take_stack();',
            post_context => [],
          },
        ],
        [],
      ];
  };

  # As for parse errors of Template Toolkit: the stack of a compile error
  # ends in Mojo::Template
  it 'names the template and line of a compile error' => sub {
    is_deeply template_frames_of_render(['broken', format => 'html']), [
      {
        in_app => json_true,
        module => 'broken.html.ep',
        filename => 'broken.html.ep',
        abs_path => "$template_dir/broken.html.ep",
        lineno => 2,
        pre_context => ['a'],
        context_line => '% my $x = ;',
        post_context => ['b'],
      },
    ];
  };

  it 'names no file of a template rendered again from text' => sub {
    my $mt = Mojo::Template->new(name => 'template "page.html.ep"');
    $mt->render_file("$template_dir/page.html.ep");
    my $output = $mt->name('template "y.html.ep"')->render(
      qq{y\n% die "y\\n";\n},
    );

    is_deeply
      template_frames(
        Sentry::Internal::Exception->new(thrown => $output)->caller_frames,
      ),
      [
        {
          in_app => json_true,
          module => 'y.html.ep',
          filename => 'y.html.ep',
          lineno => 2,
        },
      ];
  };

  # The renderer has no file of them: no file of that name is read
  it 'names templates of a DATA section, without file' => sub {
    is_deeply template_frames_of_render(['fails', format => 'html']), [
      {
        in_app => json_true,
        module => 'fails.html.ep',
        filename => 'fails.html.ep',
        lineno => 1,
      },
    ];
  };

  it 'names templates rendered on their own without directories' => sub {
    my $span = start_root_span();

    Mojo::Template->new->render_file("$template_dir/page.html.ep");
    Mojo::Template->new->render('x');
    Mojo::Template->new(name => 'mail/welcome.txt.ep')->render('x');

    is_deeply [map { $_->{description} } children($span)->@*],
      ['page.html.ep', '<inline>', 'mail/welcome.txt.ep'];
  };

  it 'propagates exceptions and finishes the span' => sub {
    my $span = start_root_span();

    stub('Mojo::Template', 'parse', sub { die "parse failed\n" });

    eval { Mojo::Template->new->render('foo') };
    is_deeply
      [$@, map { defined $_->{timestamp}, $_->{status} } children($span)->@*],
      ["parse failed\n", 1, 'error'];
  };

  # Mojo::Template returns the exception of a failed template instead of
  # dying, also for cached templates (process)
  it 'marks the span of a failed template as failed' => sub {
    my $span = start_root_span();
    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->renderer->classes(['main']);
    my $c = $app->build_controller;

    eval { $c->render_to_string($_, format => 'html') }
      for qw(fails fails order);
    Mojo::Template->new(name => 'inline fails')->render('% die "failed\n";');

    is_deeply [map { [$_->{description}, $_->{status}] } children($span)->@*],
      [
        ['fails.html.ep', 'error'],
        ['fails.html.ep', 'error'],
        ['order.html.ep', 'ok'],
        ['inline fails', 'error'],
      ];
  };

  # As Mojolicious names its templates, also those of a DATA section
  for my $name (
    'template "foo.html.ep"',
    'template "foo.html.ep" from DATA section',
  ) {
    it "fixes the stack trace of $name" => sub {
      my $scope = Sentry::Scope->get_current_scope;
      my $span = start_root_span();

      my $mt = Mojo::Template->new(
        name => $name,
        namespace => 'Mojo::Template::Sandbox::deadbeef',
      );
      my $output = $mt->render(
        "line 1\n<% Fixture::MojoTemplate::fails_in_helper(); %>\n",
      );
      my @frames =
        Sentry::Internal::Stacktrace->new(
          caller_frames => $output->frames,
        )->frames->@[-2, -1];

      # The template frame is named like the template file, also as
      # module, and has no function; the helper's function is kept
      is_deeply
        [map { [$_->module, $_->filename, $_->line, $_->function] } @frames],
        [
          ['foo.html.ep', 'foo.html.ep', 2, undef],
          [
            'Fixture::MojoTemplate',
            File::Spec->abs2rel($INC{'Fixture/MojoTemplate.pm'}),
            8,
            'Fixture::MojoTemplate::fails_in_helper',
          ],
        ];
    };
  }

  it 'strips the generated namespace of templates from subroutines' => sub {
    my %templates = ('Mojo::Template::Sandbox::f00' => {});
    is_deeply
      [
        map {
          Sentry::Integration::MojoTemplate::rewritten_frame(
            \%templates,
            $_,
          )->[3]
        } ['Other', 'file', 1, 'Mojo::Template::Sandbox::f00::url_for'],
          ['Other', 'file', 2, 'Mojo::Template::Sandbox::f00X::url_for'],
          ['Other', 'file', 3, 'Mojo::Template::Sandbox::f00::__ANON__'],
      ],
      ['url_for', 'Mojo::Template::Sandbox::f00X::url_for', ''];
  };

  # The integration of the current client counts, not the one installed
  for my $case (
    [
      'fix_stacktrace disabled',
      {
        integrations => [
          Sentry::Integration::MojoTemplate->new(fix_stacktrace => 0),
        ],
      },
    ],
    [
      'the integration disabled',
      { disabled_integrations => ['Sentry::Integration::MojoTemplate'] },
    ],
  ) {
    my ($what, $options) = $case->@*;
    it "leaves frames alone with $what in the client" => sub {
      my $mt = Mojo::Template->new(
        name => 'template "x.html.ep"',
        namespace => 'Mojo::Template::Sandbox::cafe',
      );
      my $output = $mt->render('<% die "boom"; %>');
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(options => $options),
      );

      is_deeply
        [
          map { $_->module // '' } Sentry::Internal::Stacktrace->new(
            caller_frames => $output->frames,
          )->frames->@[-1],
        ],
        ['Mojo::Template::Sandbox::cafe'];
    };
  }

  # E.g. main, as in Mojo::Template's documentation: its other code keeps
  # its names
  it 'renames only template code in a namespace of the application' => sub {
    Mojo::Template->new(
      name => 'template "x.html.ep"',
      namespace => 'My::App',
    )->render('x');
    my @frames =
      Sentry::Internal::Stacktrace->new(caller_frames => [
        ['My::App', '/app/lib/My/App.pm', 3, 'My::App::helper'],
        ['My::App', '/app/lib/My/App.pm', 9, 'My::App::run'],
        ['main', '/app/script.pl', 1, 'My::App::__ANON__'],
      ])->frames->@*;

    is_deeply [map { [$_->module // '', $_->function // ''] } @frames],
      [['', ''], ['My::App', 'My::App::__ANON__'], ['My::App', 'My::App::run']];
  };

  it 'does not fix stacktrace when fix_stacktrace is false' => sub {
    $use_integration->(fix_stacktrace => 0);
    my $scope = Sentry::Scope->get_current_scope;
    my $span = start_root_span();

    my $mt = Mojo::Template->new(
      name => 'tmpl foo',
      namespace => 'Mojo::Template::Sandbox::deadbeef',
    );
    my $output = $mt->render('<% die "boom"; %>');
    my $frame =
      Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => $output->frames,
      )->frames->[-1];

    is_deeply [ref $output, $frame->module, $frame->filename],
      ['Mojo::Exception', 'Mojo::Template::Sandbox::deadbeef', 'tmpl foo'];
  };
};

runtests;

__DATA__
@@ order.html.ep
order <%= 2 * 2 %>
@@ fails.html.ep
% die "boom\n";
