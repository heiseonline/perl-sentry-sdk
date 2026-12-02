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

use Mojo::Exception;
use Mojo::Template;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::MojoTemplate;
use Sentry::Stacktrace;
use Sentry::Tracing::Span;
use Sentry::Integration::Patcher qw(restore_all);
use Test::Exception;

my $HELPER_DIE_LINE;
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

  it 'propagates exceptions and finishes the span' => sub {
    my $span = Sentry::Tracing::Span->new();
    Sentry::Scope->get_current_scope->set_span($span);

    no warnings 'redefine';
    local *Mojo::Template::parse = sub { die "parse failed\n" };

    throws_ok { Mojo::Template->new->render('foo') } qr/^parse failed$/;
    is_deeply [map { defined $_->timestamp, $_->status } $span->spans->@*],
      [1, 'internal_error'];
  };

  it 'fixes stacktrace' => sub {
    $integration->fix_stacktrace(1);
    my $scope = Sentry::Scope->get_current_scope;
    my $span  = Sentry::Tracing::Span->new();
    $scope->set_span($span);

    my $mt = Mojo::Template->new(
      name      => 'tmpl foo',
      namespace => 'Mojo::Template::Sandbox::deadbeef'
    );
    my $output = $mt->render("line 1\n<% main::fails_in_helper(); %>\n");
    my @frames = Sentry::Stacktrace->new(caller_frames => $output->frames)
      ->frames->@[-2, -1];

    # The template frame has neither module nor function, the helper's
    # function is kept
    is_deeply [map { [$_->module, $_->filename, $_->line, $_->function] }
        @frames],
      [
        ['',     'tmpl foo', 2,                undef],
        ['main', __FILE__,   $HELPER_DIE_LINE, 'main::fails_in_helper'],
      ];
  };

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

    is ref $output, 'Mojo::Exception';
    my ($module, $filename, undef, $subroutine) = $output->frames->[0]->@*;
    is $module,     'Mojo::Template::Sandbox::deadbeef';
    is $filename,   'tmpl foo';
    is $subroutine, 'Mojo::Template::__ANON__';
  };
};

runtests;
