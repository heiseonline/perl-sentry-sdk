package Local::PrivateSubs;
use Sentry::Internal::Base;

use Exporter     qw(import);
use PPI          ();
use Scalar::Util qw(refaddr);

our @EXPORT_OK = qw(foreign_private_calls foreign_private_data);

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

# The private data of other packages that the tests in @$files use, judged
# against the packages of @$library and of the files: arguments named
# with a leading underscore given to a constructor (->new(_x => ...)) of
# another package, stubs, spies, wraps and hides of private methods of
# the SDK's or the tests' packages (stub('Class', '_x', ...)), and hash
# entries with a leading underscore of objects other than $self
# ($object->{_x}, $$object{_x}, $data->{a}{_x}). Returns { file, line,
# name, message } like foreign_private_calls. Finds what the source shows:
# arguments in variables or computed escape it, as do constructors called
# on a variable named $class, $package or $self outside of main.
sub foreign_private_data ($files, $library = $files) {
  my %packages;
  _collect(\%packages, {}, $_)
    for @$library, grep { !_contains($library, $_) } @$files;
  return
    sort { $a->{file} cmp $b->{file} || $a->{line} <=> $b->{line} }
    map { _private_data_in($_, \%packages) } @$files;
}

use constant _MOCKS => { map { ($_ => 1) } qw(stub spy wrap hide) };

sub _private_data_in ($file, $packages) {
  my @found;
  for my $token (_tokens($file)) {
    my ($package, $element, $previous) = @$token;
    my $line = $element->line_number;
    if ($element eq 'new' && $previous eq '->') {
      next if _is_own_invocant($element, $package, $packages);
      push @found,
        map { _found($file, $line, $_, "$package gives $_ to a constructor") }
        _private_arguments($element->snext_sibling);
    } elsif ($element->isa('PPI::Token::Word') && _MOCKS->{"$element"}) {
      my $list = $element->snext_sibling;
      next if !$list || !$list->isa('PPI::Structure::List');
      my $arguments = $list->schild(0) or next;
      my ($class, $method)
        = grep { $_->isa('PPI::Token::Quote') } $arguments->schildren;
      next if !$method || $method->string !~ /\A_/;
      next if !$packages->{ $class->string };
      push @found,
        _found($file, $line, $method->string,
          "$package mocks " . $class->string . '::' . $method->string);
    } elsif ($element eq '{'
      && $element->parent->isa('PPI::Structure::Subscript')) {
      my $name = _private_key($element->parent) // next;
      next if _is_own_entry($element->parent);
      push @found,
        _found($file, $line, $name, "$package reads $name of an object");
    }
  }
  return @found;
}

# The name of {_x} or {'_x'} that subscripts a reference: after ->, after
# another subscript or after $$object
sub _private_key ($subscript) {
  return undef if $subscript->start ne '{';
  my $before = $subscript->sprevious_sibling // return undef;
  return undef
    if !($before eq '->' || $before->isa('PPI::Structure::Subscript'))
    && !($before->isa('PPI::Token::Symbol')
      && ($before->sprevious_sibling // '') eq '$');
  my ($key) = $subscript->schildren;
  $key = $key->schild(0) if $key && $key->isa('PPI::Statement');
  return undef if !$key;
  my $name = $key->isa('PPI::Token::Quote') ? $key->string : "$key";
  return $name =~ /\A_\w+\z/ ? $name : undef;
}

# $self->{_x}: a package's own object. Entries below it are data of others.
sub _is_own_entry ($subscript) {
  my $arrow = $subscript->sprevious_sibling;
  return $arrow eq '->' && ($arrow->sprevious_sibling // '') eq '$self';
}

# Own::Package->new and __PACKAGE__->new, in a package other than main also
# $class->new, $package->new, $self->new and ref($self)->new. Constructors
# of packages that are neither the SDK's nor the tests' are not judged.
sub _is_own_invocant ($new, $package, $packages) {
  my $arrow    = $new->sprevious_sibling;
  my $invocant = $arrow && $arrow->sprevious_sibling;
  return !!0 if !$invocant;
  return !!1 if "$invocant" eq $package || $invocant eq '__PACKAGE__';
  return !$packages->{"$invocant"} if $invocant->isa('PPI::Token::Word');
  return !!0                       if $package eq 'main';
  return !!1
    if $invocant->isa('PPI::Structure::List')
    && "$invocant" =~ /\A\(\s*\$self\s*\)\z/
    && ($invocant->sprevious_sibling // '') eq 'ref';
  return !!grep { "$invocant" eq $_ } '$class', '$package', '$self';
}

# The names with a leading underscore before => among the arguments, given
# as list or as hash reference
sub _private_arguments ($list) {
  return () if !$list || !$list->isa('PPI::Structure::List');
  my $expression = $list->schild(0) // return ();
  my @children   = $expression->schildren;
  if (@children == 1 && $children[0]->isa('PPI::Structure::Constructor')) {
    $expression = $children[0]->schild(0) // return ();
    @children   = $expression->schildren;
  }
  my @names;
  for my $index (0 .. $#children - 1) {
    my $child = $children[$index];
    next if $children[$index + 1] ne '=>';
    my $name
      = $child->isa('PPI::Token::Quote') ? $child->string
      : $child->isa('PPI::Token::Word')  ? "$child"
      :                                    next;
    push @names, $name if $name =~ /\A_\w/;
  }
  return @names;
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
