package Local::PrivateSubs;
use Sentry::Internal::Base;

use Exporter     qw(import);
use PPI          ();
use Scalar::Util qw(refaddr);

our @EXPORT_OK = qw(foreign_private_calls);

# Subroutines and methods with a leading underscore belong to their package:
# no other package calls them, not even a subclass, and no subclass
# overrides one its base class calls as method (the base class would call
# the subclass's private method). Returns { file, line, name, message } for
# each place in @$files breaking this, judged against the packages of
# @$library and of the files. Finds what the source shows: calls of
# computed names (->$name, can('_x'), string evals), private names
# imported or given as strings (e.g. methods of other distributions an
# integration wraps) escape it, a call on an object of another class
# passes if the calling package has a private method of that name itself,
# and subs generated at run time count as undefined.
sub foreign_private_calls ($files, $library = $files) {
  my %packages;
  my %called;    # private names called as methods anywhere
  my @all = (@$library, grep { !_contains($library, $_) } @$files);
  _collect(\%packages, \%called, $_) for @all;
  return
    sort { $a->{file} cmp $b->{file} || $a->{line} <=> $b->{line} }
    map({ _calls_in($_, \%packages) } @$files),
    _overrides(\%packages, \%called, $files);
}

sub _found ($file, $line, $name, $message) {
  return { file => $file, line => $line, name => $name, message => $message };
}

sub _contains ($list, $item) {
  return !!grep { $_ eq $item } @$list;
}

my %Documents;

sub _document ($file) {
  return $Documents{$file} //= do {
    my $document = PPI::Document->new($file)
      or die "$file: " . PPI::Document->errstr . "\n";
    $document->index_locations;    # before pruning: the lines of the file
    $document->prune($_) for qw(PPI::Token::Pod PPI::Token::Comment);
    $document;
  };
}

# The package in effect at $element: a package statement to the end of the
# block it is in, one with a block of its own in that block
sub _package_of ($element) {
  for (my $node = $element; $node; $node = $node->parent) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    return $node->namespace if $node->isa('PPI::Statement::Package');
    for (
      my $sibling = $node->sprevious_sibling;
      $sibling;
      $sibling = $sibling->sprevious_sibling
    ) {                                                        ## no critic (ControlStructures::ProhibitCStyleForLoops)
      return $sibling->namespace
        if $sibling->isa('PPI::Statement::Package')
        && !$sibling->find_first('PPI::Structure::Block');
    }
  }
  return 'main';
}

# [package, token, previous token] of each significant token
sub _tokens ($file) {
  my ($previous, %package_of) = ('');
  my @tokens;
  for my $token (grep { $_->significant } _document($file)->tokens) {
    my $statement = $token->statement // $token;
    my $package = $package_of{ refaddr $statement } //= _package_of($statement);
    push @tokens, [$package, $token, $previous];
    $previous = "$token";
  }
  return @tokens;
}

# package => { file, private => { name => line }, parents => [names] }
sub _collect ($packages, $called, $file) {
  for my $statement (_document($file)->find('PPI::Statement')->@*) {
    my $package = _package_of($statement);
    my $entry   = $packages->{$package} //= { file => $file };
    next if $statement->isa('PPI::Statement::Package');
    my $code = "$statement";
    my @names;
    if ($statement->isa('PPI::Statement::Sub')) {
      push @names, $statement->name // ();
    } elsif ($statement->isa('PPI::Statement::Include')) {
      my $module = $statement->module // '';
      push @names, $code =~ /\b(_\w+)\s*=>/g if $module eq 'constant';
      push $entry->{parents}->@*, _parents($statement)
        if $module =~ /\A(?:parent|base|Sentry::Internal::Base)\z/;
    } elsif (($statement->schild(0) // '') eq 'has') {
      my ($declared) = $code =~ /\A has \s+ (\[ [^\]]* \] | \S+)/x;
      push @names, ($declared // '') =~ /(\w+)/g;
    } elsif ($code =~ /\@ISA\b/) {
      push $entry->{parents}->@*, $code =~ /\b[A-Z]\w*(?:::\w+)+/g;
    }
    $entry->{private}{$_} //= $statement->line_number for grep {/\A_/} @names;
  }
  for my $token (_tokens($file)) {
    my (undef, $name, $previous) = @$token;
    $called->{$name} = !!1 if $previous eq '->' && $name =~ /\A_/;
  }
  return;
}

sub _defines ($packages, $package, $name) {
  my $entry = $packages->{$package} // return !!0;
  return exists $entry->{private}{$name};
}

# Sentry::Internal::Base takes -base for itself
sub _parents ($include) {
  my @words = map {
        $_->isa('PPI::Token::Quote')            ? $_->string
      : $_->isa('PPI::Token::QuoteLike::Words') ? $_->literal
      : ()
  } $include->schildren;
  return ((grep { !/\A-/ } @words),
    "$include" =~ /\s-base\b/ ? $include->module : ());
}

sub _calls_in ($file, $packages) {
  my @found;
  for my $token (_tokens($file)) {
    my ($package, $word, $previous) = @$token;
    next
      if !$word->isa('PPI::Token::Word') && !$word->isa('PPI::Token::Symbol');
    my $line = $word->line_number;
    my $name = "$word" =~ s/\A&//r;
    if ($previous eq '->' && $name =~ /\A_/) {
      push @found,
        _found($file, $line, $name,
          "$package calls method $name of another package")
        if !_defines($packages, $package, $name);
    } elsif ($name =~ /\A(\w+(?:::\w+)*)::(_\w+)\z/
      && $1 ne $package
      && ($previous eq '->' || $packages->{$1})) {
      push @found, _found($file, $line, $2, "$package calls $name");
    }
  }
  return @found;
}

sub _ancestors ($packages, $package, $seen = {}) {
  return
    map { $seen->{$_}++ ? () : ($_, _ancestors($packages, $_, $seen)) }
    ($packages->{$package}{parents} // [])->@*;
}

sub _overrides ($packages, $called, $files) {
  my @found;
  for my $package (sort keys %$packages) {
    my $entry = $packages->{$package};
    next if !_contains($files, $entry->{file});
    for
      my $name (grep { $called->{$_} } sort keys(($entry->{private} // {})->%*))
    {
      my ($ancestor)
        = grep { _defines($packages, $_, $name) }
        _ancestors($packages, $package)
        or next;
      push @found,
        _found($entry->{file}, $entry->{private}{$name},
          $name, "$package overrides ${ancestor}::$name, called as method");
    }
  }
  return @found;
}

1;
