use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Cookbook qw(child_span);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;

{

  package My::Invoice;
  use Sentry::Internal::Base;

  sub new   ($class, %fields) { return bless {%fields}, $class }
  sub pages ($self)           { return $self->{pages} }
}

sub render_pdf ($invoice) {
  die "Font missing\n" if $invoice->pages > 100;
  return '%PDF-1.7';
}

# The recipe within a request, which it reports its error to
sub request ($invoice) {
  my $root = Sentry::SDK->start_span({ name => 'POST /invoices' });
  eval { eval recipe('custom-span') . "\n;1" or die $@ };
  my $error = $@;
  $root->end;
  return $error;
}

describe 'Recipe: measure an expensive piece of code' => sub {
  it 'sends a span with the attributes, and its status' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });

    is request(My::Invoice->new(pages => 3)),   '';
    is request(My::Invoice->new(pages => 120)), "Font missing\n";

    my %pdf = ('sentry.op' => { type => 'string', value => 'function' });
    is_matching [grep { !$_->{is_segment} } $sentry->spans->@*],
      [
        child_span(
          'render invoice PDF',
          { %pdf, 'invoice.pages' => { type => 'integer', value => 3 } }
        ),
        child_span(
          'render invoice PDF',
          { %pdf, 'invoice.pages' => { type => 'integer', value => 120 } },
          status => 'error'
        ),
      ];
  };
};

runtests;
