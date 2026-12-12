use FindBin ();
use lib "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use List::Util             qw(uniq);
use Sentry::Options        ();
use Sentry::Internal::Type ();
use Test::More;

# The options are declared once, in Sentry::Options. The reference (the
# POD of Sentry::SDK, init) and the README's table describe them; these
# tests keep them from drifting apart from the declarations.

sub slurp ($path) {
  open my $fh, q{<:encoding(UTF-8)}, $path or die "Cannot read $path: $!\n";
  local $/ = undef;
  return <$fh>;
}

my $root    = "$FindBin::RealBin/../..";
my $pod     = slurp("$root/lib/Sentry/SDK.pm");
my $readme  = slurp("$root/.github/README.md");
my @options = grep { !$_->is_internal } Sentry::Options->declarations;

# The reference of init: from its heading to the next function's
my ($reference) = $pod =~ /^=head2 init\n(.*?)^=head2 /ms
  or die "No reference of init in Sentry::SDK\n";

subtest 'the reference has a heading for every option, and no other' => sub {
  my @headings = $reference =~ /^=head3 (.+)$/mg;
  is_deeply [sort @headings], [sort +(uniq map { $_->doc } @options)];
};

subtest 'the reference lists the options by the topic declared' => sub {
  my ($by_topic) = $reference =~ /^=over\n\n(=item Basics\n.*?)^=back$/ms
    or die "No list of the options by topic\n";
  my %listed = map {
    my ($topic, $links) = /\A(.+?)\n\n(.*)\z/s;
    my @linked = $links =~ m{L</"?([^">]+)"?>}g;
    ($topic => [sort +(uniq @linked)]);
  } grep {length} split /^=item /m, $by_topic;

  my %declared;
  push $declared{ $_->topic }->@*, $_->doc for @options;
  is_deeply \%listed,
    { map { ($_ => [sort +(uniq $declared{$_}->@*)]) } keys %declared };
};

subtest 'the reference names the environment variables of options' => sub {
  my ($named) = $reference =~ /noted \((.*?)\)/s
    or die "No list of the environment variables\n";
  my @named = grep { $_ ne 'SENTRY_DEBUG' } $named =~ /C<(SENTRY_\w+)>/g;
  is_deeply [sort @named],
    [sort grep {defined} map { $_->variable } @options];
};

# | `name`, `other` | default | purpose |
my %row;
for my $line (split /\n/, $readme) {
  my ($names, $default) = $line =~ /\A\| (`\w+`(?:, `\w+`)*) \| ([^|]*) \|/
    or next;
  $row{$_} = $default for $names =~ /`(\w+)`/g;
}

subtest 'the README table has options only' => sub {
  my %declared = map { ($_->name => 1) } @options;
  is_deeply [grep { !$declared{$_} } sort keys %row], [];
};

subtest 'the README table has every option with a variable' => sub {
  is_deeply [map { $_->name }
    grep { $_->variable && !exists $row{ $_->name } } @options], [];
};

subtest 'the README table shows the variables and defaults declared' => sub {
  my %by_name = map { ($_->name => $_) } @options;
  my @wrong;
  for my $name (sort keys %row) {
    my $option = $by_name{$name} // next;
    my $shown  = $row{$name};

    # SENTRY_DEBUG is the logger's, which also takes contexts
    my @variable = $name eq 'debug' ? () : $shown =~ /`(SENTRY_\w+)`/g;
    push @wrong, "$name: variable"
      if "@variable" ne ($option->variable // '');
    my $default = shown_default($option);
    push @wrong, "$name: default" if defined $default && $shown !~ $default;
  }
  is_deeply \@wrong, [];
};

# How the table shows the default of an option: flags as on or off,
# numbers and strings as they are. Defaults made by code (lists, the host
# name) and none at all are described in words.
sub shown_default ($option) {
  return undef if ref $option->default;
  my $default = $option->default;
  if ($option->validator == Sentry::Internal::Type::FLAG) {
    return $default ? qr/\bon\b/ : qr/\boff\b/;
  }
  return undef if !defined $default;
  return qr/(?<![\w.])\Q$default\E(?![\w.])/;
}

done_testing;
