#!/usr/bin/perl
# Job as cron runs it, with SENTRY_SEND_DEFAULT_PII=1: binds to the
# directory with the credentials of a service account that expired, so its
# LDAP span names the entry. A transaction of its own.
use strict;
use warnings;

use Net::LDAP;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });
Sentry::SDK->set_tag(e2e_run => $ENV{E2E_RUN}) if $ENV{E2E_RUN};

my $transaction = Sentry::SDK->start_transaction({ name => 'staff-sync', op => 'task' });
Sentry::SDK->get_current_scope->set_span($transaction);
my $ldap   = Net::LDAP->new('ldap', timeout => 5) or die "ldap: $@\n";
my $result = $ldap->bind('uid=jane,ou=people,dc=example,dc=com', password => 'e2e-secret-expired');
$transaction->status($result->code ? 'unauthenticated' : 'ok');
$transaction->finish;
exit($result->code ? 1 : 0);
