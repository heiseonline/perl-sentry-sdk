package Sentry::Severity;
use Sentry::Base -base;

sub Fatal   {'fatal'}
sub Error   {'error'}
sub Warning {'warning'}
sub Info    {'info'}
sub Debug   {'debug'}

1;
