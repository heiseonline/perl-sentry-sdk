package Apache2::Const;
use Sentry::Internal::Base;

my %Values = (OK => 0, DECLINED => -1);

# -compile defines the constants without exporting them
sub import ($class, @args) {
  shift @args if ($args[0] // '') eq '-compile';
  for my $name (@args) {
    my $value = $Values{$name} // die "unknown constant $name";
    next if defined &{"Apache2::Const::$name"};
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *{"Apache2::Const::$name"} = sub () {$value};
  }
  return;
}

1;
