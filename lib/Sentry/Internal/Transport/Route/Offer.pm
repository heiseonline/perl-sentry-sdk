package Sentry::Internal::Transport::Route::Offer;
use Sentry::Internal::Base;

use Exporter qw(import);

# What a route (Sentry::Internal::Transport::Route) answers an offer: it
# took the envelope (sent, handed over, held back or dropped it), or the
# next route is to take it
use constant { TAKEN => true, DECLINED => false };

our @EXPORT_OK = qw(DECLINED TAKEN);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Route::Offer - Internal: the answers of a route to an offer

=head1 DESCRIPTION

Internal, see C<Sentry::Internal::Transport::Routes>.

=cut
