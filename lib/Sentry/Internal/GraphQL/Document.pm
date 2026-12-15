package Sentry::Internal::GraphQL::Document;
use Sentry::Internal::Base;

use List::Util qw(first);

use constant _OPERATION_TYPES => {
  map { ($_ => true) } qw(query mutation subscription),
};

# The tokens of GraphQL's lexical grammar, as far as finding the operations
# needs them: names, brackets and other punctuators. Whitespace, comments and
# strings are skipped, their content may look like either.
use constant _TOKEN => qr/
    \G (?:
        [\s,\x{FEFF}]+
      | \#[^\n\r]*
      | """(?:\\"""|.)*?"""
      | "(?:\\.|[^"\\\n\r])*"
      | (?<token>[_A-Za-z][_0-9A-Za-z]* | [^\s,"\#_A-Za-z])
    )
/xs;

use constant _DEPTH => {
  '{' => 1,
  '(' => 1,
  '[' => 1,
  '}' => -1,
  ')' => -1,
  ']' => -1,
};

# The type and name of the operation a request of $document executes, as
# a GraphQL server picks it: the one named $operation_name, else the only
# one. Known parts only: a document with several operations and no name
# given has none. Without a full parser.
sub operation($package, $document, $operation_name = undef) {
  my @operations = defined $document ? _operations($document) : ();
  my $operation = defined $operation_name
    ? first { ($_->{name} // '') eq $operation_name } @operations
    : @operations == 1
      ? $operations[0]
      : undef;

  my %operation = ($operation // {})->%*;
  $operation{name} = $operation_name if defined $operation_name;
  return \%operation;
}

# The operation definitions on the top level of the document: a keyword,
# right after it its name if any, up to the selection set; or a selection
# set alone (a query). Fragments are skipped like anything else.
sub _operations($document) {
  my (@operations, $definition, $previous);
  my $depth = 0;
  my $token = _TOKEN;

  while ($document =~ /$token/gc) {
    my $current = $+{token} // next;
    if ($depth == 0) {
      if ($current eq '{') {
        push @operations, $definition // { type => 'query' }
          if ref $definition || !defined $definition;
        $definition = undef;
      } elsif (!defined $definition) {
        $definition = _OPERATION_TYPES->{$current} ? { type => $current } : '';
      } elsif (
        ref $definition &&
        !exists $definition->{name} &&
        $previous eq $definition->{type} &&
        $current =~ /\A[_A-Za-z]/
      ) {
        $definition->{name} = $current;
      }
    }
    $depth += _DEPTH->{$current} // 0;
    $depth = 0 if $depth < 0;
    $previous = $current;
  }
  return @operations;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::GraphQL::Document - The operation of a GraphQL request

=head1 SYNOPSIS

  my $operation = Sentry::Internal::GraphQL::Document->operation(
    'query GetUser($id: ID!) { user(id: $id) { name } }',
  );
  # { type => 'query', name => 'GetUser' }

=head1 DESCRIPTION

Finds the operation a GraphQL request executes in its query document, for
the spans and events of GraphQL clients, without a GraphQL parser: names
and brackets are enough, strings and comments are skipped.

=head1 METHODS

=head2 operation

  my $operation = Sentry::Internal::GraphQL::Document->operation(
    $document,
    $operation_name,
  );

The C<type> (C<query>, C<mutation> or C<subscription>) and C<name> of the
operation the request executes, as far as they are known: the operation
named C<$operation_name> if given, else the only operation of the document.
A document with several operations and no name given yields no type and no
name; an anonymous operation has no name. Never dies, also not on invalid
documents.

=cut
