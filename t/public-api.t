use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use B          ();
use File::Find ();
use Pod::Simple::SimpleTree;
use Sentry::SDK;

my $Lib = "$FindBin::RealBin/../lib";

# The modules outside Sentry::Internal::, by name
sub public_modules () {
  my @modules;
  File::Find::find(
    sub {
      return if !/\.pm\z/;
      my $name = $File::Find::name =~ s{\A\Q$Lib\E/}{}r =~ s{\.pm\z}{}r;
      push @modules, $name =~ s{/}{::}gr if $name !~ m{\ASentry/Internal/};
    },
    $Lib
  );
  return sort @modules;
}

# What the section PUBLIC API of Sentry::SDK names: its links, and the
# namespaces it names as C<Foo::*>
sub documented_modules () {
  my $tree
    = Pod::Simple::SimpleTree->new->parse_file("$Lib/Sentry/SDK.pm")->root;
  my ($in_section, @linked, @namespaces);
  my $walk;
  $walk = sub ($node) {
    return if !ref $node;
    my ($type, $attributes, @children) = $node->@*;
    if ( $type eq 'L'
      && $attributes->{type} eq 'pod'
      && !$attributes->{section}) {
      push @linked, "$attributes->{to}";
    }
    push @namespaces, $children[0] =~ s/::\*\z//r
      if $type eq 'C' && $children[0] =~ /::\*\z/;
    $walk->($_) for @children;
  };
  for my $node (@{$tree}[2 .. $#$tree]) {
    if ($node->[0] eq 'head1') {
      $in_section = $node->[2] eq 'PUBLIC API';
      next;
    }
    $walk->($node) if $in_section;
  }
  return (\@linked, \@namespaces);
}

# The subroutines of a package that are imported functions (and `has`):
# they would be callable as its methods, e.g. Sentry::SDK->try_catch
sub imported_subs ($package) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  my $stash = \%{"${package}::"};
  return [
    sort grep {
      my $code = ref \$stash->{$_} eq 'GLOB' && *{ $stash->{$_} }{CODE};
      my $gv   = $code                       && B::svref_2object($code)->GV;
      $_ ne 'import'
        && $code
        && ($_ eq 'has' || ($gv->NAME eq $_ && $gv->STASH->NAME ne $package));
    } keys $stash->%*
  ];
}

describe 'The public API' => sub {
  my @public = public_modules();

  it 'is what Sentry::SDK documents as such' => sub {
    my ($linked, $namespaces) = documented_modules();
    my %documented   = map { ($_ => 1) } $linked->@*, 'Sentry::SDK';
    my @undocumented = grep {
      my $module = $_;
      !$documented{$module} && !grep { index($module, "${_}::") == 0 }
        $namespaces->@*
    } grep { $_ ne 'Sentry::Uwe' } @public;
    my %public      = map  { ($_ => 1) } @public;
    my @not_modules = grep { /\ASentry::/ && !$public{$_} } $linked->@*;

    is_deeply [\@undocumented, \@not_modules], [[], []];
  };

  it 'has no imported functions as methods' => sub {
    my %imported;
    for my $module (@public) {
      # Optional dependencies (Mojolicious, Plack, CGI::Application)
      eval { require(($module =~ s{::}{/}gr) . '.pm'); 1 } or do {
        die $@ if $@ !~ m{\ACan't locate (?!Sentry/)};
        next;
      };
      my $subs = imported_subs($module);
      $imported{$module} = $subs if $subs->@*;
    }

    is_deeply [\%imported, \@Sentry::SDK::ISA], [{}, []];
  };
};

runtests;
