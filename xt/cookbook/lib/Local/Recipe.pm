package Local::Recipe;
use Sentry::Internal::Base;

use Exporter 'import';
use Cwd            qw(abs_path);
use File::Basename qw(dirname);

our @EXPORT_OK = qw(recipe recipe_names);

# The recipes of the README are its code blocks marked
# <!-- recipe: name -->. The tests of xt/cookbook run them as they are
# written there, so the README cannot drift from what works.

use constant README =>
  abs_path(dirname(__FILE__) . '/../../../../.github/README.md');

sub _readme () {
  die "No README at @{[ README // 'its place' ]}\n"
    if !defined README || !-f README;
  open my $fh, '<:encoding(UTF-8)', README
    or die 'Cannot read ' . README . ": $!\n";
  local $/;
  return scalar <$fh>;
}

# Each recipe: its name, the code and the README line the code starts at
sub _recipes () {
  my $readme = _readme();
  my @recipes;
  while ($readme =~ m{^<!-- recipe: (\S+) -->\n```\w*\n(.*?)^```$}msg) {
    my ($name, $code) = ($1, $2);
    my $line = 1 + (substr($readme, 0, $-[2]) =~ tr/\n//);
    push @recipes, { name => $name, code => $code, line => $line };
  }
  return @recipes;
}

sub recipe_names () {
  return map { $_->{name} } _recipes();
}

# The code of the recipe, to eval: errors and warnings name the README line
sub recipe ($name) {
  my @found = grep { $_->{name} eq $name } _recipes();
  die "The README has @{[ scalar @found ]} recipes named $name\n"
    if @found != 1;
  return sprintf qq{#line %d "%s"\n%s}, $found[0]{line}, README,
    $found[0]{code};
}

1;
