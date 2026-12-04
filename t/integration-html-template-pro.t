use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require HTML::Template::Pro; 1 }
    or Test::More::plan(skip_all => 'HTML::Template::Pro is not installed');
}

use File::Temp qw(tempdir);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test;

my $path      = tempdir(CLEANUP => 1);
my %templates = (
  'page.tmpl' => '<TMPL_INCLUDE NAME="head.tmpl"><p><TMPL_VAR text></p>',
  'head.tmpl' => '<h1>Hi</h1>',
  'loop.tmpl' => '<TMPL_LOOP rows><TMPL_VAR n></TMPL_LOOP>',
);

for my $name (keys %templates) {
  open my $fh, '>', "$path/$name" or die "$path/$name: $!";
  print {$fh} $templates{$name};
  close $fh or die "$path/$name: $!";
}

my $sentry;

# [op, description, status, parent's description] of the spans
sub recorded_spans ($code) {
  my $transaction = Sentry::Scope->get_current_scope->start_transaction(
    { name => 'GET /', op => 'http.server' });
  my @result = Sentry::Scope->with_scope(sub ($scope) {
    $scope->set_span($transaction);
    return $code->();
  });
  $transaction->finish;

  my ($event) = $sentry->transactions->@*;
  my %description_of
    = map { ($_->{span_id} => $_->{description}) } $event->{spans}->@*;
  $description_of{ $event->{contexts}{trace}{span_id} } = 'transaction';

  return [
    [
      map { [
        $_->@{qw(op description status origin)},
        $description_of{ $_->{parent_span_id} }
      ] } $event->{spans}->@*
    ],
    @result
  ];
}

sub template (@options) {
  return HTML::Template::Pro->new(path => [$path], @options);
}

sub span_of ($name) {
  return [
    'template.render', $name, undef, 'auto.template.html_template_pro',
    'transaction'
  ];
}

describe 'Sentry::Integration::HTMLTemplatePro' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  it 'records rendering, which includes reading and parsing' => sub {
    is_deeply recorded_spans(sub {
      my $template = template(filename => 'page.tmpl');
      $template->param(text => 'body');
      return $template->output;
      }),
      [[span_of('page.tmpl')], '<h1>Hi</h1><p>body</p>'];
  };

  it 'names templates from text inline, and records loops once' => sub {
    is_deeply recorded_spans(sub {
      my $loop = template(filename => 'loop.tmpl');
      $loop->param(rows => [map { { n => $_ } } 1 .. 3]);
      return $loop->output, template(scalarref => \'<TMPL_VAR x>')->output;
      }),
      [[span_of('loop.tmpl'), span_of('<inline>')], '123', ''];
  };

  it 'prints to a file handle as without the SDK' => sub {
    my $output = '';
    open my $fh, '>', \$output or die $!;
    recorded_spans(
      sub { template(filename => 'head.tmpl')->output(print_to => $fh) });
    close $fh or die $!;

    is $output, '<h1>Hi</h1>';
  };

  it 'renders as without the SDK outside of a transaction' => sub {
    my $template = template(filename => 'page.tmpl');
    $template->param(text => 'x');

    is_deeply [$template->output, scalar $sentry->envelopes->@*],
      ['<h1>Hi</h1><p>x</p>', 0];
  };
};

runtests;
