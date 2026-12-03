use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require HTML::Template; 1 }
    or Test::More::plan(skip_all => 'HTML::Template is not installed');
}

use File::Temp qw(tempdir);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test;

my $path      = tempdir(CLEANUP => 1);
my %templates = (
  'page.tmpl'  => '<TMPL_INCLUDE NAME="head.tmpl"><p><TMPL_VAR text></p>',
  'head.tmpl'  => '<h1>Hi</h1>',
  'loop.tmpl'  => '<TMPL_LOOP rows><TMPL_VAR n></TMPL_LOOP>',
  'calls.tmpl' => '<TMPL_VAR nested>',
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
  return HTML::Template->new(path => [$path], @options);
}

describe 'Sentry::Integration::HTMLTemplate' => sub {
  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  it 'records parsing and rendering, named after the file' => sub {
    is_deeply recorded_spans(sub {
      my $template = template(filename => 'page.tmpl');
      $template->param(text => 'body');
      return $template->output;
      }),
      [
        [
          [
            'template.parse', 'page.tmpl',
            undef,            'auto.template.html_template',
            'transaction'
          ],
          [
            'template.render', 'page.tmpl',
            undef,             'auto.template.html_template',
            'transaction'
          ],
        ],
        '<h1>Hi</h1><p>body</p>',
      ];
  };

  it 'names templates from text inline, whatever case the options have' =>
    sub {
      is_deeply recorded_spans(sub {
        template(ScalarRef => \'<TMPL_VAR x>')->output;
        template(FILENAME  => 'head.tmpl')->output;
        return;
      })->[0],
      [
        map { (
          [
            'template.parse', $_, undef, 'auto.template.html_template',
            'transaction'
          ],
          [
            'template.render', $_, undef, 'auto.template.html_template',
            'transaction'
          ]
        ) } '<inline>',
        'head.tmpl'
      ];
    };

  it 'gives the rows of a loop no spans' => sub {
    my $template = template(filename => 'loop.tmpl');
    $template->param(rows => [map { { n => $_ } } 1 .. 3]);

    is_deeply recorded_spans(sub { $template->output }),
      [
        [[
          'template.render', 'loop.tmpl',
          undef,             'auto.template.html_template',
          'transaction'
        ]],
        '123'
      ];
  };

  it 'makes spans of code called while rendering children of the template' =>
    sub {
      my $template = template(filename => 'calls.tmpl');
      $template->param(
        nested => sub { template(filename => 'head.tmpl')->output });

      is_deeply [map { [$_->@[1, 4]] }
        recorded_spans(sub { $template->output })->[0]->@*],
      [
        ['calls.tmpl', 'transaction'],
        ['head.tmpl',  'calls.tmpl'],
        ['head.tmpl',  'calls.tmpl'],
      ];
    };

  it 'marks a failing template and leaves the error unchanged' => sub {
    my $error = eval { template(filename => 'missing.tmpl'); 1 } ? undef : $@;

    # HTML::Template confesses: the stack trace includes the SDK's frames
    like $error,
      qr/\AHTML::Template->new\(\) : Cannot open included file missing\.tmpl : file not found\. at \Q$INC{'HTML\/Template.pm'}\E line \d+\.\n/;
    is_deeply recorded_spans(sub {
      eval { template(filename => 'missing.tmpl') };
      return;
      })->[0],
      [[
        'template.parse', 'missing.tmpl',
        'internal_error', 'auto.template.html_template',
        'transaction'
      ]];
  };

  it 'keeps the croak location of output' => sub {
    my $template = template(filename => 'head.tmpl');
    my $line     = __LINE__ + 1;
    my $error    = eval { $template->output('odd'); 1 } ? undef : $@;

    like $error,
      qr/odd number of parameters to output\(\)! at \Q${\ __FILE__}\E line $line\.\n/;
  };

  it 'renders as without the SDK outside of a transaction' => sub {
    my $template = template(filename => 'page.tmpl');
    $template->param(text => 'x');

    is_deeply [$template->output, scalar $sentry->envelopes->@*],
      ['<h1>Hi</h1><p>x</p>', 0];
  };
};

runtests;
