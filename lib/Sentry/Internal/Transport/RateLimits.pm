package Sentry::Internal::Transport::RateLimits;
use Sentry::Internal::Base -base;

# https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/

use List::Util                            qw(max min);
use Sentry::Internal::Clock               ();
use Sentry::Internal::Logger              qw(logger);
use Sentry::Internal::Text                qw(trim truncate);
use Sentry::Internal::Transport::Response ();
use Sentry::Internal::Try                 qw(try_catch);
use Time::Local                           qw(timegm);

use constant _ALL_CATEGORIES      => '';
use constant _DEFAULT_RETRY_AFTER => 60;

# A header comes from anywhere, e.g. a proxy: the log shows its start
use constant _MAX_LOGGED_HEADER => 100;

# Sentry's own limits rarely last longer; an exhausted quota may (until the
# end of the billing period), and costs a rejected request per hour then.
# Without a cap, a broken proxy's header would silence the SDK for good.
use constant _MAX_RETRY_AFTER => 3600;

# Sentry may send fractions of a second. ASCII digits: \d also matches
# those of other scripts, which are no numbers to perl.
use constant _SECONDS => qr/\A[0-9]+(?:\.[0-9]+)?\z/;

use constant _MONTH_INDEX => do {
  my @months = qw(jan feb mar apr may jun jul aug sep oct nov dec);
  +{ map { ($months[$_] => $_) } 0 .. $#months };
};

# category (its string) => until when, by the monotonic clock: setting the system's
# time must not end or prolong a limit
has _until => (is => 'lazy', default => sub { {} });

# $category: a Sentry::Internal::DataCategory
sub is_limited ($self, $category) {
  return $self->limited_until($category) > Sentry::Internal::Clock::monotonic();
}

sub limited_until ($self, $category) {
  return max map { $self->_until->{$_} // 0 } _ALL_CATEGORIES, $category->value;
}

# Every response may carry rate limits, not only 429. A 429 whose header
# has no entry to read limits all categories like one without header.
# $response: a Sentry::Internal::Transport::Response
sub update ($self, $response) {
  my $now     = Sentry::Internal::Clock::monotonic();
  my $limits  = $response->rate_limits // '';
  my $applied = grep { $self->_apply_limit($now, $_) } split /,/, $limits;
  return if $applied || !$response->is_rate_limited;

  $self->_limit(_ALL_CATEGORIES, $now, _retry_after($response->retry_after));
  return;
}

# <retry_after>:<categories>:<scope>:<reason_code>:<namespaces>. Returns
# whether it could be read.
sub _apply_limit ($self, $now, $limit) {
  my ($retry_after, $categories) = split /:/, trim($limit);
  return !!0 unless defined $retry_after && $retry_after =~ _SECONDS;

  my @categories = grep {length} split /;/, $categories // '';
  $self->_limit($_, $now, $retry_after)
    for @categories ? @categories : _ALL_CATEGORIES;
  return !!1;
}

sub _limit ($self, $category, $now, $seconds) {
  my $until   = $now + min($seconds, _MAX_RETRY_AFTER);
  my $current = $self->_until->{$category} // 0;
  $self->_until->{$category} = $until if $until > $current;
  return;
}

# Seconds or an HTTP-date, which only the wall clock can tell the time to
sub _retry_after ($value) {
  return _DEFAULT_RETRY_AFTER unless defined $value;
  return $value if $value =~ _SECONDS;

  my $epoch = _http_date($value);
  return max 0, $epoch - Sentry::Internal::Clock::now() if defined $epoch;

  logger->log(
    'Unreadable '
      . Sentry::Internal::Transport::Response::RETRY_AFTER_HEADER
      . ', waiting '
      . _DEFAULT_RETRY_AFTER
      . ' seconds: '
      . truncate($value, _MAX_LOGGED_HEADER),
    __PACKAGE__
  );
  return _DEFAULT_RETRY_AFTER;
}

# IMF-fixdate, the format servers must send (RFC 9110), e.g.
# "Sun, 06 Nov 1994 08:49:37 GMT"
sub _http_date ($value) {
  my ($day, $month, $year, $hour, $minute, $second)
    = $value =~ /\A\s*\w{3},\s+([0-9]{2})\s+(\w{3})\s+([0-9]{4})\s+
      ([0-9]{2}):([0-9]{2}):([0-9]{2})\s+GMT\s*\z/x
    or return undef;
  my $index = _MONTH_INDEX->{ lc $month } // return undef;

  return
    scalar try_catch(
      sub { timegm($second, $minute, $hour, $day, $index, $year) },
      sub ($) {undef});
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::RateLimits - Internal: the rate limits Sentry announced

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Keeps the
end of the rate limits per data category from the C<X-Sentry-Rate-Limits>
and C<Retry-After> headers of Sentry's responses, see L<rate
limiting|https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/>
and L<Sentry::SDK/"SENDING">.

=cut
