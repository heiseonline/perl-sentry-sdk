package Local::PayloadSchema;
use v5.30;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(dirname);
use File::Spec ();
use JSON::PP ();
use List::Util qw(all any);
use Scalar::Util qw(refaddr);

# The JSON Schemas of what the SDK sends, as the conformance tests and the
# generated table of Local::PayloadFields see them: those of the
# TypeScript types of @sentry/core (typescript/sentry-core.schema.json),
# with the patches of supplement.json applied. See .github/CONTRIBUTING.md.

use constant DIR => File::Spec->rel2abs(dirname(__FILE__) . '/../..');

sub decode_file($class, $path) {
  open my $fh, q(<:raw), $path or die "$path: $!\n";
  local $/;
  return JSON::PP->new->decode(scalar <$fh>);
}

# Of a file of the schema directory
sub read_json($class, $name) {
  return $class->decode_file(DIR . "/$name");
}

# Sorted and indented, so that a regeneration shows as a readable diff
sub write_json($class, $name, $data) {
  my $path = DIR . "/$name";
  open my $fh, q(>:raw), $path or die "$path: $!\n";
  print {$fh} JSON::PP->new->canonical->pretty->indent_length(2)->encode($data);
  close $fh or die "$path: $!\n";
  return;
}

sub new($class) {
  my $self = bless {
    versions => $class->read_json('versions.json'),
    supplement => $class->read_json('supplement.json'),
    schema => $class->read_json('typescript/sentry-core.schema.json'),
    conventions => $class->read_json(
      q(conventions/attribute-types.json),
    )->{types},
  }, $class;
  $self->_patch($_) for $self->{supplement}{patches}->@*;
  my $attributes = $self->{supplement}{attributes};
  $self->{conventions}{$_} = $attributes->{$_}{type} for keys %$attributes;
  return $self;
}

sub versions($self) {
  $self->{versions};
}
sub supplement($self) {
  $self->{supplement};
}
sub schema($self) {
  $self->{schema};
}
# The type of each attribute sentry-conventions knows, as the SDK sends it
sub conventions($self) {
  $self->{conventions};
}

# The definition names of the item and of the envelope headers of an item
# type, undef for types without one
sub item_definition($self, $type) {
  return $self->{supplement}{items}{$type};
}

sub envelope_header_definition($self, $type) {
  return $self->{supplement}{envelope_headers}{$type};
}

sub item_types($self) {
  return sort keys $self->{supplement}{items}->%*;
}

# A path is a JSON pointer, but a step [key=value] picks the element of an
# array (anyOf) whose property key is the constant value: no patch depends
# on the order the generator writes variants in.
sub _patch($self, $patch) {
  for my $path ($patch->{paths} ? $patch->{paths}->@* : $patch->{path}) {
    my @steps = map { s/~1/\//gr =~ s/~0/~/gr } split m{/}, $path =~ s{\A/}{}r;
    my $last = pop @steps;
    my $parent = $self->{schema};
    $parent = _step($parent, $_, $path) for @steps;
    die "$path: no object to patch\n" if ref $parent ne 'HASH';
    my $found = _without_description($parent->{$last});
    die "$path: expected " .
      _canonical($patch->{replaces}) .
      ', found ' .
      _canonical($found) .
      "\n"
      if exists $patch->{replaces} &&
        _canonical($found) ne _canonical($patch->{replaces});
    $parent->{$last} = $patch->{schema};
  }
  return;
}

sub _step($node, $step, $path) {
  if ($step =~ /\A\[(\w+)=(.+)\]\z/) {
    my ($key, $value) = ($1, $2);
    die "$path: $step needs an array\n" if ref $node ne 'ARRAY';
    my @found = grep {
      my $property = ($_->{properties} // {})->{$key};
      ref $property eq 'HASH' && ($property->{const} // '') eq $value;
    } $node->@*;
    die "$path: " . @found . " elements match $step\n" if @found != 1;
    return $found[0];
  }
  my $next =
    ref $node eq 'ARRAY'
      ? $node->[$step]
      : ref $node eq 'HASH' && exists $node->{$step}
        ? $node->{$step}
        : undef;
  die "$path: nothing at $step\n" if !ref $next;
  return $next;
}

# Descriptions are documentation, which may change without the type
sub _without_description($schema) {
  return $schema if ref $schema ne q(HASH);
  my %schema = %$schema;
  delete $schema{description};
  return \%schema;
}

sub _canonical($data) {
  return JSON::PP->new->canonical->allow_nonref->encode($data);
}

# The definition a node of field_table is of, if any
sub definition_of($self, $node) {
  return $self->{definitions}{refaddr $node};
}

sub definition($self, $name) {
  return $self->{schema}{definitions}{$name} // die "No definition $name\n";
}

sub _resolve($self, $schema) {
  return $schema if ref $schema ne 'HASH' || !$schema->{'$ref'};
  my $name = $schema->{'$ref'} =~ s{\A#/definitions/}{}r;
  $name =~ s/%([0-9A-F]{2})/chr hex $1/ge;
  return ($self->definition($name), $name);
}

# --- The table of Local::PayloadFields --------------------------------------
#
# A node is a leaf (number, integer, string) or a container:
#   [object => { field => node }, node of other fields or undef]
#   [array  => node of the elements]
#   [union  => discriminating field, { its value => object node }]
# Booleans, null and what may be of several types are no node: the walk
# leaves them as they are. So are containers without a node inside.

sub field_table($self) {
  my %items;
  for my $type ($self->item_types) {
    my $item = $self->_item_tuple($type);
    $items{$type} = [map { $self->node($_) } $item->{schema}{items}->@*];
  }
  my $headers = $self->{supplement}{envelope_headers};
  my %envelope_headers = map {
    ($_ => $self->node({ '$ref' => "#/definitions/$headers->{$_}" }))
  } sort keys %$headers;
  return { items => \%items, envelope_headers => \%envelope_headers };
}

# The [headers, payload] schema of an item type and its JSON pointer: of a
# union of item types (sessions), the variant whose type header is that type
sub _item_tuple($self, $type) {
  my $name = $self->item_definition($type) // die "No item type $type\n";
  my $schema = $self->definition($name);
  my @tuples = $schema->{anyOf}
    ? map {
      {
        schema => $schema->{anyOf}[$_],
        pointer => "/definitions/$name/anyOf/$_",
      }
    } 0 .. $schema->{anyOf}->$#*
    : { schema => $schema, pointer => "/definitions/$name" };
  my @matching = grep {
    my ($header) = $self->_resolve($_->{schema}{items}[0]);
    my $types = $header->{properties}{type};
    ($types->{const} // '') eq $type ||
      any { $_ eq $type } ($types->{enum} // [])->@*;
  } @tuples;
  die "No item schema for $type\n" if @matching != 1;
  return $matching[0];
}

# The JSON pointer of the [headers, payload] schema of an item type
sub item_pointer($self, $type) {
  return $self->_item_tuple($type)->{pointer};
}

sub node($self, $schema, $seen = {}) {
  return undef if ref $schema ne 'HASH';
  my ($resolved, $name) = $self->_resolve($schema);
  if (defined $name) {
    return $self->{nodes}{$name} if exists $self->{nodes}{$name};
    die "$name is recursive: type it in supplement.json\n" if $seen->{$name};
    local $seen->{$name} = 1;
    my $node = $self->{nodes}{$name} = $self->node($resolved, $seen);
    $self->{definitions}{refaddr $node} //= $name if ref $node;
    return $node;
  }

  return $self->_any_of($schema->{anyOf}, $seen) if $schema->{anyOf};

  my @types = ref $schema->{type} ? $schema->{type}->@* : $schema->{type} // ();
  @types = grep { $_ ne 'null' } @types;
  return undef if @types != 1;
  my ($type) = @types;
  return $type if $type eq 'number' || $type eq 'integer' || $type eq 'string';

  if ($type eq 'array') {
    my $items = $self->node($schema->{items}, $seen);
    return defined $items ? [array => $items] : undef;
  }
  return undef if $type ne 'object';
  my %fields;
  for my $field (sort keys(($schema->{properties} // {})->%*)) {
    my $node = $self->node($schema->{properties}{$field}, $seen);
    $fields{$field} = $node if defined $node;
  }
  my $other = $self->node($schema->{additionalProperties}, $seen);
  return %fields || defined $other ? [object => \%fields, $other] : undef;
}

# Variants telling themselves apart by a constant field are a union; else
# what all variants have in common
sub _any_of($self, $variants, $seen) {
  my @variants = grep { !(ref $_ eq 'HASH' && $_->{not}) } $variants->@*;
  my @resolved = map { ($self->_resolve($_))[0] } @variants;
  my $first = $resolved[0]{properties} // {};
  for my $candidate (sort keys %$first) {
    next if !all {
      my $property = ($_->{properties} // {})->{$candidate};
      ref $property eq 'HASH' && defined $property->{const};
    } @resolved;
    my %union;
    for my $variant (@resolved) {
      my $node = $self->node($variant, $seen);
      $union{$variant->{properties}{$candidate}{const}} = $node
        if defined $node;
    }
    return %union ? [union => $candidate, \%union] : undef;
  }
  return _merge(map { $self->node($_, $seen) } @variants);
}

# The node of a value of any of the nodes: the same leaf, or an object of
# the fields every node has, of the same type. A field some variant leaves
# untyped or lacks stays untyped: a value of that variant must not change.
sub _merge(@nodes) {
  return undef if !@nodes || any { !defined } @nodes;
  my $first = _canonical($nodes[0]);
  return $nodes[0] if all { _canonical($_) eq $first } @nodes;
  return undef if any { ref $_ ne 'ARRAY' || $_->[0] ne 'object' } @nodes;

  my %fields;
  for my $field (sort keys $nodes[0][1]->%*) {
    my $node = $nodes[0][1]{$field};
    $fields{$field} = $node if all {
      defined $_->[1]{$field} &&
        _canonical($_->[1]{$field}) eq _canonical($node)
    } @nodes;
  }
  my $other = $nodes[0][2];
  $other = undef
    if !defined $other ||
      any {
        !defined $_->[2] || _canonical($_->[2]) ne _canonical($other)
      } @nodes;
  return %fields || defined $other ? [object => \%fields, $other] : undef;
}

1;
