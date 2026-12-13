use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval {
    require HTML::Template::Pro;
    1;
  } or Test::More::plan(skip_all => 'HTML::Template::Pro is not installed');
}

use File::Temp qw(tempdir);
use Local::Recorded qw(recorded_spans);
use Sentry::Integration::HTMLTemplatePro;
use Sentry::SDK;
use Sentry::Test;

my $path = tempdir(CLEANUP => 1);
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

sub template(@options) {
  return HTML::Template::Pro->new(path => [$path], @options);
}

sub span_of($name) {
  return [
    'template.render',
    $name,
    'ok',
    'auto.template.html_template_pro',
    'root',
  ];
}

describe 'Sentry::Integration::HTMLTemplatePro' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  it 'records rendering, which includes reading and parsing' => sub {
    is_deeply
      recorded_spans(sub {
        my $template = template(filename => 'page.tmpl');
        $template->param(text => 'body');
        return $template->output;
      }),
      [[span_of('page.tmpl')], '<h1>Hi</h1><p>body</p>'];
  };

  it 'names templates from text inline, and records loops once' => sub {
    is_deeply
      recorded_spans(sub {
        my $loop = template(filename => 'loop.tmpl');
        $loop->param(rows => [map { { n => $_ } } 1 .. 3]);
        return $loop->output, template(scalarref => \'<TMPL_VAR x>')->output;
      }),
      [[span_of('loop.tmpl'), span_of('<inline>')], '123', ''];
  };

  it 'prints to a file handle as without the SDK' => sub {
    my $output = '';
    open my $fh, '>', \$output or die $!;
    recorded_spans(sub {
      template(filename => 'head.tmpl')->output(print_to => $fh);
    });
    close $fh or die $!;

    is $output, '<h1>Hi</h1>';
  };

  # It adds no frames of templates, unlike Sentry::Integration::HTMLTemplate
  it 'takes no fix_stacktrace' => sub {
    like dies {
      Sentry::Integration::HTMLTemplatePro->new(fix_stacktrace => 0)
    }, qr/fix_stacktrace/;
  };

  it 'renders as without the SDK outside of a span' => sub {
    my $template = template(filename => 'page.tmpl');
    $template->param(text => 'x');

    is_deeply [$template->output, scalar $sentry->envelopes->@*],
      ['<h1>Hi</h1><p>x</p>', 0];
  };
};

runtests;
