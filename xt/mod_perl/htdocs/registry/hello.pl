use strict;
use warnings;

my %query = map { split /=/, $_, 2 } split /&/, $ENV{QUERY_STRING} // '';

Sentry::SDK->set_user({ id => $query{user} }) if $query{user};
Sentry::SDK->set_tag(script => 'hello');
Sentry::SDK->capture_message("hello $query{capture}") if $query{capture};

print "Content-Type: text/plain\n\n";
print "hello\n";
