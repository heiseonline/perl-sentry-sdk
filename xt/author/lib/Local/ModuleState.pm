package Local::ModuleState;
use Sentry::Internal::Base;

use Exporter qw(import);
use PPI      ();

our @EXPORT_OK = qw(unregistered_state);

# Module state is what a file-scope variable holds once code assigned to it
# after its declaration. Every piece of it is forgotten by
# Sentry::Internal::Process->reset_for_tests, and that of the process by a
# forked child too: a variable a reset of the registry
# (register_reset, register_test_reset) mentions counts as registered,
# a per-process value (per_process) is never assigned again. Returns
# { file, line, variable } for each variable of $file that is neither.
#
# Assigned means: by an assignment operator (also to an element or
# through a reference it holds), ++ and --, a list assignment, s/// or
# tr///, or push, unshift, pop, shift, splice, delete or undef. Changes
# through references taken (\%x), aliases (for, map) and methods of
# objects the variable holds escape it, as does local, which undoes
# itself. Not checked: package variables (our), which the SDK sets with
# local, and field hashes (fieldhash my %x), whose entries go with the
# objects they belong to.
sub unregistered_state ($file) {
  my $document = PPI::Document->new($file)
    or die "$file: " . PPI::Document->errstr . "\n";
  $document->index_locations;
  $document->prune($_) for qw(PPI::Token::Pod PPI::Token::Comment);

  my %registered = map { ($_ => 1) } _registered($document);
  my @found;
  for my $declaration (_file_scope_declarations($document)) {
    for my $variable ($declaration->variables) {
      next if $registered{$variable};
      next if !_is_assigned_later($document, $declaration, $variable);
      push @found,
        {
          file     => $file,
          line     => $declaration->line_number,
          variable => $variable,
        };
    }
  }
  return @found;
}

my %REGISTRY = map { ($_ => 1) } qw(register_reset register_test_reset);

# The variables the resets of the registry mention, also in subroutines of
# the file they name (\&reset, reset())
sub _registered ($document) {
  my %subs
    = map { ($_->name => $_) }
    grep  { defined $_->name }
    ($document->find('PPI::Statement::Sub') || [])->@*;
  my @registered;
  for my $word ($document->find('PPI::Token::Word')->@*) {
    next if !$REGISTRY{"$word"};
    my $statement = $word->statement or next;
    next if $statement->isa('PPI::Statement::Sub');    # the registry's own
    my @named
      = grep {defined}
      map    { $subs{s/\A&//r} }
      map    {"$_"} ($statement->find('PPI::Token::Symbol') || [])->@*,
      ($statement->find('PPI::Token::Word') || [])->@*;
    push @registered,
      map { $_->symbol }
      map { ($_->find('PPI::Token::Symbol') || [])->@* } $statement, @named;
  }
  return @registered;
}

# my declarations outside subroutines and the blocks of control structures
# (directly in the file, a package block or a bare block), and state
# declarations anywhere
sub _file_scope_declarations ($document) {
  return
    grep { $_->type eq 'state' || ($_->type eq 'my' && _is_file_scope($_)) }
    ($document->find('PPI::Statement::Variable') || [])->@*;
}

sub _is_file_scope ($statement) {
  my $parent = $statement->parent;
  while (!$parent->isa('PPI::Document')) {
    return !!0 if !$parent->isa('PPI::Structure::Block');
    my $owner = $parent->parent;
    my $bare  = $owner->isa('PPI::Statement::Compound')
      && !$owner->schild(0)->isa('PPI::Token::Word');
    return !!0 if !$owner->isa('PPI::Statement::Package') && !$bare;
    $parent = $owner->parent;
  }
  return !!1;
}

my %ASSIGNING_OPERATOR = map { ($_ => 1) }
  qw(= += -= *= /= .= %= x= **= &= |= ^= <<= >>= &&= ||= //= ++ --);
my %ASSIGNING_FUNCTION
  = map { ($_ => 1) } qw(push unshift pop shift splice delete undef chomp chop);

# A state variable is seen in its subroutine only
sub _is_assigned_later ($document, $declaration, $variable) {
  my $scope = $document;
  if ($declaration->type eq 'state') {
    $scope = $declaration->parent;
    $scope = $scope->parent
      while $scope->parent && !$scope->isa('PPI::Statement::Sub');
  }
  for my $symbol (($scope->find('PPI::Token::Symbol') || [])->@*) {
    next       if $symbol->symbol ne $variable;
    next       if $symbol->statement == $declaration;
    return !!1 if _is_in_sub($symbol) && _is_assigned($symbol);
  }
  return !!0;
}

# Code that runs after the module is loaded: what runs while it loads
# builds its constants
sub _is_in_sub ($element) {
  for (my $node = $element->parent; $node; $node = $node->parent) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    return !!1 if $node->isa('PPI::Statement::Sub');
    return !!1
      if $node->isa('PPI::Structure::Block')
      && ($node->sprevious_sibling // '') eq 'sub';
  }
  return !!0;
}

sub _is_assigned ($symbol) {
  my $before = $symbol->sprevious_sibling;
  return !!0 if $before && $before eq 'local';
  $before = $before->sprevious_sibling
    while $before && $before->isa('PPI::Token::Cast');
  return !!1
    if $before
    && $before->isa('PPI::Token::Operator')
    && ($before eq '++' || $before eq '--');
  return !!1 if _is_argument_of_assigning_function($symbol);

  # Past subscripts and dereferences: $x{a}, $x->[0]{b}, $x->@*
  my $after = $symbol->snext_sibling;
  while ($after) {
    if ($after->isa('PPI::Structure::Subscript')) {
      $after = $after->snext_sibling;
    } elsif ($after eq '->') {
      $after = $after->snext_sibling;
      $after = $after->snext_sibling
        if $after
        && ( $after->isa('PPI::Structure::Subscript')
          || $after->isa('PPI::Token::Cast')
          || $after =~ /\A[\@%\$]\*\z/);
    } else {
      last;
    }
  }
  return !!1 if !$after && _is_in_assigned_list($symbol);
  return !!0 if !$after;
  return !!1
    if $after->isa('PPI::Token::Operator') && $ASSIGNING_OPERATOR{$after};
  return !!1
    if $after eq '=~' && ($after->snext_sibling // '') =~ /\A(?:s|tr|y)\W/;
  return _is_in_assigned_list($symbol);
}

# push @x, push $x->@*, push(@x, ...), delete $x{a}, undef $x
sub _is_argument_of_assigning_function ($symbol) {
  my $element = $symbol;
  my $before  = $element->sprevious_sibling;
  if (!$before) {
    my $expression = $element->parent;
    my $list       = $expression && $expression->parent;
    return !!0 if !$list || !$list->isa('PPI::Structure::List');
    return !!0 if $expression->schild(0) != $symbol;
    $before = $list->sprevious_sibling;
  }
  $before = $before->sprevious_sibling
    while $before && $before->isa('PPI::Token::Cast');
  return !!0 if !$before || !$before->isa('PPI::Token::Word');
  return !!$ASSIGNING_FUNCTION{"$before"};
}

# ($x, $y) = ...
sub _is_in_assigned_list ($symbol) {
  my $expression = $symbol->parent;
  my $list       = $expression && $expression->parent;
  return !!0 if !$list || !$list->isa('PPI::Structure::List');
  my $after = $list->snext_sibling;
  return !!($after && $after->isa('PPI::Token::Operator') && $after eq '=');
}

1;
