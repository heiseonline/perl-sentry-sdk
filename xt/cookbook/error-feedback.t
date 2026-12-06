use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::NeedsMojolicious;

use File::Path      qw(make_path);
use File::Temp      ();
use Local::Cookbook qw(mojo_app request_error_event);
use Local::Event    qw(message_event);
use Local::Match  qw(anything hex_id is_matching of_type string_matching uuid);
use Local::Recipe qw(recipe);
use Sentry::SDK;
use Sentry::Test;
use Test::Mojo;

# The recipe's template, where Mojolicious looks for it
sub template_dir () {
  my $dir      = File::Temp->newdir;
  my $template = recipe('error-feedback/template') =~ s/\A#line .*\n//r;
  open my $fh, '>', "$dir/exception.production.html.ep" or die $!;
  print {$fh} $template;
  close $fh or die $!;
  return $dir;
}

describe 'Recipe: show an error id on the error page and collect feedback' =>
  sub {
    it 'shows the id of the error, and links the feedback to it' => sub {
      my $sentry    = Sentry::Test->start;
      my $templates = template_dir();
      my $app       = mojo_app();
      $app->mode('production');
      $app->renderer->paths(["$templates"]);
      eval recipe('error-feedback') . "\n;1" or die $@;
      $app->routes->get('/fails' => sub ($c) { die "Something failed\n" });

      my $t = Test::Mojo->new($app);
      $t->get_ok('/fails')->status_is(500);
      my $event_id = $sentry->last_event->{event_id};
      $t->content_like(qr/Error id: \Q$event_id\E/);
      my $dom   = $t->tx->res->dom;
      my $field = $dom->at('input[name=event_id]')->attr('value');
      my $token = $dom->at('input[name=csrf_token]')->attr('value');
      $t->post_ok('/feedback', form => { message => 'forged' })->status_is(403);
      $t->post_ok(
        '/feedback',
        form => {
          csrf_token => $token,
          event_id   => $field,
          message    => 'I only clicked Pay'
        }
      )->status_is(200)->content_is('Thank you!');

      is $field, $event_id, 'the form holds the id';
      is_matching $sentry->events,
      [request_error_event(GET => '/fails', 'Something failed')];
      is_matching $sentry->feedback,
      [
        message_event(
          type     => 'feedback',
          contexts => {
            feedback => {
              associated_event_id => $event_id,
              message             => 'I only clicked Pay',
            },
            os      => of_type('HASH'),
            runtime => of_type('HASH'),
            trace   => {
              parent_span_id => hex_id(16),
              span_id        => hex_id(16),
              trace_id       => uuid(),
            },
          },
          modules => { Mojolicious => anything() },
          request => {
            data => {
              csrf_token => '[Filtered]',
              event_id   => $event_id,
              message    => 'I only clicked Pay'
            },
            env     => of_type('HASH'),
            headers => of_type('HASH'),
            method  => 'POST',
            url     => string_matching(qr{/feedback\z}),
          },
          transaction => 'POST /feedback',
        )
      ];
    };
  };

runtests;
