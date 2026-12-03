use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use File::Temp qw(tempdir);
use Mojo::Exception;
use Mojo::Template;
use Mojolicious;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::MojoTemplate;
use Sentry::Stacktrace;
use Sentry::Tracing::Span;
use Sentry::Integration::Patcher qw(restore_all);
use Test::Exception;

my $template_dir = tempdir(CLEANUP => 1);
{
  open my $fh, '>', "$template_dir/page.html.ep" or die $!;
  print {$fh} 'page <%= 1 + 1 %>';
  close $fh or die $!;
}

my $HELPER_DIE_LINE;

# The spans of what the renderer renders, as [description, compiled], and
# the output
sub rendered_by_app (@renderings) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->renderer->paths([$template_dir])->classes(['main']);
  my $c = $app->build_controller;

  my $span = Sentry::Tracing::Span->new;
  Sentry::Scope->get_current_scope->set_span($span);
  my @output = map {
    my $o = eval { $c->render_to_string(@$_) };
    $o // $@
  } @renderings;

  return [
    [map { [$_->{description}, $_->{data}{compiled}] } $span->spans->@*],
    \@output
  ];
}

sub fails_in_helper { $HELPER_DIE_LINE = __LINE__; die "boom\n" }

describe 'Sentry::Integration::MojoTemplate' => sub {
  my $integration;

  before each => sub {
    Sentry::Scope->_reset;
    $integration = Sentry::Integration::MojoTemplate->new(
      tracing        => 1,
      fix_stacktrace => 1,
    );
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { integrations => [$integration] }));

    $integration->setup_once(sub { });
  };

  after each => sub {
    restore_all();
  };

  it 'creates a span when rendering template' => sub {
    my $scope = Sentry::Scope->get_current_scope;
    my $span  = Sentry::Tracing::Span->new();
    $scope->set_span($span);

    my $mt = Mojo::Template->new(name => 'tmpl foo');
    $mt->render('foo');

    is scalar $span->spans->@*, 1;
    my %tmpl_span = $span->spans->[0]->%*;
    is $tmpl_span{description}, 'tmpl foo';
    is $tmpl_span{op},          'template.render';
    is_deeply $tmpl_span{data}, { compiled => 'no' };
  };

  it 'records templates of the renderer by name, also cached ones' => sub {
    is_deeply rendered_by_app(
      (['page',  format => 'html']) x 2,
      (['order', format => 'html']) x 2,
      (['inline' => '<%= 3 %>']) x 2,
      ),
      [
        [
          ['page.html.ep',  'no'],
          ['page.html.ep',  'yes'],
          ['order.html.ep', 'no'],
          ['order.html.ep', 'yes'],
          ['<inline>',      'no'],
          ['<inline>',      'yes'],
        ],
        ["page 2\n", "page 2\n", "order 4\n", "order 4\n", "3\n", "3\n"],
      ];
  };

  it 'fixes the stack frames of cached templates too' => sub {
    my ($spans, $exceptions)
      = rendered_by_app((['fails', format => 'html']) x 2)->@*;

    is_deeply [
      $spans,
      map { [
        map { $_->[0] } grep { $_->[1] =~ /fails\.html\.ep/ } $_->frames->@*
      ] } @$exceptions
      ],
      [[['fails.html.ep', 'no'], ['fails.html.ep', 'yes']], [''], ['']];
  };

  it 'names templates rendered on their own without directories' => sub {
    my $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);

    Mojo::Template->new->render_file("$template_dir/page.html.ep");
    Mojo::Template->new->render('x');
    Mojo::Template->new(name => 'mail/welcome.txt.ep')->render('x');

    is_deeply [map { $_->{description} } $span->spans->@*],
      ['page.html.ep', '<inline>', 'mail/welcome.txt.ep'];
  };

  it 'propagates exceptions and finishes the span' => sub {
    my $span = Sentry::Tracing::Span->new();
    Sentry::Scope->get_current_scope->set_span($span);

    no warnings 'redefine';
    local *Mojo::Template::parse = sub { die "parse failed\n" };

    throws_ok { Mojo::Template->new->render('foo') } qr/^parse failed$/;
    is_deeply [map { defined $_->timestamp, $_->status } $span->spans->@*],
      [1, 'internal_error'];
  };

  # Mojo::Template returns the exception of a failed template instead of
  # dying, also for cached templates (process)
  it 'marks the span of a failed template as failed' => sub {
    my $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->renderer->classes(['main']);
    my $c = $app->build_controller;

    eval { $c->render_to_string($_, format => 'html') }
      for qw(fails fails order);
    Mojo::Template->new(name => 'inline fails')->render('% die "failed\n";');

    is_deeply [map { [$_->{description}, $_->{status}] } $span->spans->@*],
      [
        ['fails.html.ep', 'internal_error'],
        ['fails.html.ep', 'internal_error'],
        ['order.html.ep', undef],
        ['inline fails',  'internal_error'],
      ];
  };

  # As Mojolicious names its templates, also those of a DATA section
  for my $name ('template "foo.html.ep"',
    'template "foo.html.ep" from DATA section') {
    it "fixes the stack trace of $name" => sub {
      $integration->fix_stacktrace(1);
      my $scope = Sentry::Scope->get_current_scope;
      my $span  = Sentry::Tracing::Span->new();
      $scope->set_span($span);

      my $mt = Mojo::Template->new(
        name      => $name,
        namespace => 'Mojo::Template::Sandbox::deadbeef'
      );
      my $output = $mt->render("line 1\n<% main::fails_in_helper(); %>\n");
      my @frames = Sentry::Stacktrace->new(caller_frames => $output->frames)
        ->frames->@[-2, -1];

      # The template frame has neither module nor function and is named
      # like the template file, the helper's function is kept
      is_deeply [map { [$_->module, $_->filename, $_->line, $_->function] }
          @frames],
        [
          [undef, 'foo.html.ep', 2,                undef],
          [undef, __FILE__,      $HELPER_DIE_LINE, 'main::fails_in_helper'],
        ];
    };
  }

  it 'strips a namespace with regex metacharacters literally' => sub {
    my $exception = Mojo::Exception->new('x');
    $exception->frames([
      ['Other', 'file', 1, 'Foo.Bar::render'],
      ['Other', 'file', 2, 'FooXBar::render'],
      ['Other', 'file', 3, 'Foo.Bar::__ANON__'],
    ]);

    Sentry::Integration::MojoTemplate::_fix_template_stack_frames('Foo.Bar',
      $exception);

    is_deeply [map { $_->[3] } $exception->frames->@*],
      ['render', 'FooXBar::render', ''];
  };

  it 'does not fix stacktrace when fix_stacktrace is false' => sub {
    $integration->fix_stacktrace(0);
    my $scope = Sentry::Scope->get_current_scope;
    my $span  = Sentry::Tracing::Span->new();
    $scope->set_span($span);

    my $mt = Mojo::Template->new(
      name      => 'tmpl foo',
      namespace => 'Mojo::Template::Sandbox::deadbeef'
    );
    my $output = $mt->render('<% die "boom"; %>');

    is_deeply [ref $output, [$output->frames->[0]->@[0, 1, 3]]],
      [
        'Mojo::Exception',
        [
          'Mojo::Template::Sandbox::deadbeef', 'tmpl foo',
          'Mojo::Template::__ANON__'
        ]
      ];
  };
};

runtests;

__DATA__
@@ order.html.ep
order <%= 2 * 2 %>
@@ fails.html.ep
% die "boom\n";
