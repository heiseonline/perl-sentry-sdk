use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                qw(debug_log_of);
use Sentry::Internal::CallContext ();
use Sentry::Internal::Integration ();
use Sentry::Internal::Phases      ();
use Sentry::Internal::Process     ();
use Sentry::SDK;
use Sentry::Transport::Memory;

# Every patched function of the SDK, with a phase of its integration
# failing: the application gets what the original returned or threw, and
# the failure is logged. The original is a stand-in, the phases before the
# failing one stand-ins changing nothing: what is tested is the boundary
# every phase set gets, whatever its phases do.

# All integrations of the SDK but those of servers whose setup changes the
# process (CGI's STDOUT, mod_perl's handlers)
my %SERVERS
  = map { ($_ => 1) } qw(Sentry::Integration::CGI Sentry::Integration::ModPerl);
my @Integrations
  = grep { !$SERVERS{$_} } Sentry::Internal::Integration->default_classes;
Sentry::Internal::Integration->load($_) for @Integrations;

{

  package My::Traced;
  sub run { return 'ran' }
}

# The modules the integrations instrument, those installed here: the phase
# sets are made once they are loaded
for
  my $module (map { Sentry::Internal::Integration->modules($_) } @Integrations)
{
  eval "require $module; 1" or note "Not loadable here: $module";    ## no critic (BuiltinFunctions::ProhibitStringyEval)
}

my $Exception = bless {}, 'My::Exception';

# In place of the phases that do not fail: they change nothing
my %UNCHANGED = (
  before    => sub (@) {'state'},
  arguments => sub ($integration, $context, $state, @args) {@args},
  after     => sub (@) { },
  finally   => sub (@) { },
  result    => sub ($integration, $context, $state, $outcome) {
    $outcome->result;
  },
);

my %ORIGINAL = (
  returns => sub (@) { wantarray ? qw(list of values) : 'scalar value' },
  dies    => sub (@) { die $Exception },
);

# What the application gets from $code in $want, as [returned, thrown]
sub outcome_of ($want, $code) {
  my @result;
  my $ok = eval {
    if    ($want)         { @result = $code->() }
    elsif (defined $want) { $result[0] = $code->() }
    else                  { $code->() }
    1;
  };
  return $ok ? [\@result, undef] : [undef, $@];
}

describe 'A patched function of the SDK' => sub {
  before all => sub {
    Sentry::Internal::Process->reset_for_tests;
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      transport            => Sentry::Transport::Memory->new,
      default_integrations => 0,
      integrations         => [map { $_->new } @Integrations],
      functions_to_trace   => [{ qualified_name => 'My::Traced::run' }],
      traces_sample_rate   => 1,
    });
    My::Traced::run();
  };

  it 'has phase sets' => sub {
    my %owners  = map  { ($_->owner => 1) } Sentry::Internal::Phases->made;
    my @missing = grep { !$owners{$_} && $_->is_active } @Integrations;
    is_deeply \@missing,
      [qw(Sentry::Integration::DieHandler Sentry::Integration::Modules)],
      'of all integrations instrumenting something but those patching nothing';
  };

  # And once before returned its state, finally ends the call (e.g. its
  # span), whichever other phase failed
  it 'leaves the call to the application if any phase fails' => sub {
    my $context = Sentry::Internal::CallContext->current;
    my (@wrong, $finished);
    for my $set (Sentry::Internal::Phases->made) {
      my $integration = $set->owner && $context->integration($set->owner);
      for my $failing (grep { $set->has_phase($_) } sort keys %UNCHANGED) {
        my $hook = sub ($name, $phase) {
          return undef if $name ne $set->name;
          return sub (@) { die "injected\n" }
            if $phase eq $failing;
          return sub (@) { $finished = 1; () }
            if $phase eq 'finally';
          return $UNCHANGED{$phase};
        };
        for my $does (sort keys %ORIGINAL) {
          for my $want (!!1, !!0, undef) {
            my $original = $ORIGINAL{$does};
            my $outcome;
            $finished = !!0;
            my $log = debug_log_of {
              $outcome = outcome_of(
                $want,
                sub {
                  Sentry::Internal::Phases->with_hook(
                    $hook,
                    sub {
                      Sentry::Internal::Phases::call($set, $integration,
                        $context, $original, 'argument');
                    }
                  );
                }
              );
            };
            my $expected = outcome_of($want, sub { $original->('argument') });
            my $logged   =()= $log =~ /\Q${\ $set->name }: $failing failed\E/g;

            # Only phases that run: before and arguments always, the
            # others when the call returned, after and finally also when
            # it died
            my $runs = $does eq 'returns'
              || $failing =~ /\A(?:before|arguments|after|finally)\z/;
            push @wrong, join ' ', $set->name, $failing, $does,
              $want // 'void'
              if !eq_deeply_outcome($outcome, $expected)
              || $logged != ($runs ? 1 : 0)
              || $set->has_phase('finally')
              && $failing !~ /\A(?:before|finally)\z/
              && !$finished;
          }
        }
      }
    }

    note scalar(Sentry::Internal::Phases->made) . ' phase sets';
    is_deeply \@wrong, [];
  };
};

# Equal, the exception the same object
sub eq_deeply_outcome ($got, $expected) {
  return $got->[1] == $expected->[1] if ref $expected->[1];
  return !defined $got->[1]
    && join("\0", $got->[0]->@*) eq join("\0", $expected->[0]->@*);
}

runtests;
