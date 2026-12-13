#!/usr/bin/perl
# Job as cron runs it, with SENTRY_SEND_DEFAULT_PII=1: binds to the
# directory with the credentials of a service account that expired, so its
# LDAP span names the entry. A root span of its own.
use strict;
use warnings;

use Net::LDAP;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};
Sentry::SDK->set_attributes({ e2e_run => $ENV{E2E_RUN} }) if $ENV{E2E_RUN};

my $root = Sentry::SDK->start_span({
  name => 'staff-sync',
  attributes => { 'sentry.op' => 'task' },
});
my $ldap = Net::LDAP->new('ldap', timeout => 5) or die "ldap: $@\n";
my $result = $ldap->bind(
  'uid=jane,ou=people,dc=example,dc=com',
  password => 'e2e-secret-expired',
);
$root->set_status($result->code ? 'error' : 'ok');
$root->end;
exit($result->code ? 1 : 0);
