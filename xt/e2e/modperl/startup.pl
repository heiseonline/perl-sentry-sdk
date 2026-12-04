# Loaded in the parent process at startup, as mod_perl applications do. The
# DSN, release and environment come from SENTRY_* variables (PerlPassEnv).
use strict;
use warnings;

use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });

1;
