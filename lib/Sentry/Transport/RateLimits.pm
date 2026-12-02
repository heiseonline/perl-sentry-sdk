package Sentry::Transport::RateLimits;
use Mojo::Base -base, -signatures;

# https://develop.sentry.dev/sdk/expected-features/rate-limiting/

use HTTP::Status qw(HTTP_TOO_MANY_REQUESTS);
use List::Util   qw(max);
use Mojo::Date;
use Readonly qw(Readonly);
use Time::HiRes;

Readonly my $ALL_CATEGORIES      => '';
Readonly my $DEFAULT_RETRY_AFTER => 60;

has _until => sub { {} };    # category => epoch

sub is_limited ($self, $category, $now = Time::HiRes::time) {
  return $self->limited_until($category) > $now;
}

sub limited_until ($self, $category) {
  return max map { $self->_until->{$_} // 0 } $ALL_CATEGORIES, $category;
}

# Every response may carry rate limits, not only 429
sub update ($self, $code, $headers, $now = Time::HiRes::time) {
  if (defined(my $limits = $headers->header('X-Sentry-Rate-Limits'))) {
    $self->_apply_limit($now, $_) for split /,/, $limits;
    return;
  }

  return unless ($code // 0) == HTTP_TOO_MANY_REQUESTS;

  $self->_limit($ALL_CATEGORIES,
    $now + _retry_after($headers->header('Retry-After'), $now));
  return;
}

# <retry_after>:<categories>:<scope>:<reason_code>:<namespaces>
sub _apply_limit ($self, $now, $limit) {
  my ($retry_after, $categories) = split /:/, $limit =~ s/^\s+|\s+$//gr;
  return unless defined $retry_after && $retry_after =~ /^\d+$/;

  my @categories = grep {length} split /;/, $categories // '';
  $self->_limit($_, $now + $retry_after)
    for @categories ? @categories : $ALL_CATEGORIES;
  return;
}

sub _limit ($self, $category, $until) {
  my $current = $self->_until->{$category} // 0;
  $self->_until->{$category} = $until if $until > $current;
  return;
}

# Seconds or an HTTP-date
sub _retry_after ($value, $now) {
  return $DEFAULT_RETRY_AFTER unless defined $value;
  return $value if $value =~ /^\d+$/;

  my $epoch = Mojo::Date->new($value)->epoch;
  return $DEFAULT_RETRY_AFTER unless defined $epoch;
  return max 0, $epoch - $now;
}

1;
