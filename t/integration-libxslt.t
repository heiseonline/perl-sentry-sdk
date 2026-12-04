use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require XML::LibXSLT; 1 }
    or Test::More::plan(skip_all => 'XML::LibXSLT is not installed');
}

use File::Temp qw(tempdir);
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test;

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

my $path = tempdir(CLEANUP => 1);
my $xsl  = <<'XSL';
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform"
  xmlns:my="urn:my">
  <xsl:output method="text"/>
  <xsl:template match="a">[<xsl:value-of select="."/>]</xsl:template>
  <xsl:template match="fail"><xsl:message terminate="yes">stop</xsl:message></xsl:template>
  <xsl:template match="call"><xsl:value-of select="my:call()"/></xsl:template>
</xsl:stylesheet>
XSL

open my $fh, '>', "$path/page.xsl" or die "$path/page.xsl: $!";
print {$fh} $xsl;
close $fh or die "$path/page.xsl: $!";

sub document ($xml) { XML::LibXML->load_xml(string => $xml) }

sub span_of ($op, $name, $parent = 'transaction', $status = undef) {
  return [$op, $name, $status, 'auto.template.libxslt', $parent];
}

describe 'Sentry::Integration::LibXSLT' => sub {
  my $xslt;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    $xslt   = XML::LibXSLT->new;
  };

  it 'records compiling and transforming, named after the stylesheet' => sub {
    is_deeply recorded_spans(sub {
      my $stylesheet = $xslt->parse_stylesheet_file("$path/page.xsl");
      return $stylesheet->output_as_chars(
        $stylesheet->transform(document('<a>x</a>')));
      }),
      [
        [
          span_of('template.parse',  "$path/page.xsl"),
          span_of('template.render', "$path/page.xsl"),
        ],
        "[x]"
      ];
  };

  it 'names stylesheets after their document, or inline' => sub {
    is_deeply recorded_spans(sub {
      $xslt->parse_stylesheet(
        XML::LibXML->load_xml(location => "$path/page.xsl"))
        ->transform(document('<a/>'));
      $xslt->parse_stylesheet(document($xsl))->transform(document('<a/>'));
      return;
      })->[0],
      [
        span_of('template.parse',  "$path/page.xsl"),
        span_of('template.render', "$path/page.xsl"),
        span_of('template.parse',  '<inline>'),
        span_of('template.render', '<inline>'),
      ];
  };

  it 'makes spans of registered functions children of the stylesheet' => sub {
    my $stylesheet = $xslt->parse_stylesheet(document($xsl));
    $stylesheet->register_function('urn:my', 'call',
      sub { $xslt->parse_stylesheet_file("$path/page.xsl"); 'called' });

    is_deeply recorded_spans(sub {
      $stylesheet->output_as_chars($stylesheet->transform(
        document('<call/>')));
      }),
      [
        [
          span_of('template.render', '<inline>'),
          span_of('template.parse',  "$path/page.xsl", '<inline>'),
        ],
        'called'
      ];
  };

  it 'marks failing transformations and leaves the error unchanged' => sub {
    my $stylesheet = $xslt->parse_stylesheet(document($xsl));
    my $line       = __LINE__ + 2;
    my $error
      = eval { $stylesheet->transform(document('<fail/>')); 1 } ? undef : $@;

    like $error, qr/stop.* at \Q${\ __FILE__}\E line $line\.?\n\z/s;
    is_deeply recorded_spans(sub {
      eval { $stylesheet->transform(document('<fail/>')) };
      return;
      })->[0],
      [span_of('template.render', '<inline>', 'transaction', 'internal_error')];
  };

  it 'transforms as without the SDK outside of a transaction' => sub {
    my $stylesheet = $xslt->parse_stylesheet(document($xsl));

    is_deeply [
      $stylesheet->output_as_chars(
        $stylesheet->transform(document('<a>y</a>'))
      ),
      scalar $sentry->envelopes->@*
      ],
      ['[y]', 0];
  };
};

runtests;
