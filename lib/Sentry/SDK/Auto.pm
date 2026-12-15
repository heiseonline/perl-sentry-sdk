package Sentry::SDK::Auto;
use Sentry::Internal::Base;

use Sentry::Integration::DieHandler ();
use Sentry::SDK ();

# When loaded, not in import: `use Sentry::SDK::Auto ()` initializes, too.
# Loaded with -M, before the program is compiled, so that compile errors of
# the program are reported.
Sentry::SDK->init;

# Scripts install die handlers while they are compiled (CGI::Carp's
# fatalsToBrowser, Carp::Always), which would replace the SDK's. Loaded at
# run time (require, mod_perl), nothing follows to put it in front of.
{
  no warnings 'void'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  INIT {
    Sentry::Integration::DieHandler->to_front;
  }
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::SDK::Auto - Initialize the SDK from the environment

=head1 SYNOPSIS

=for highlighter language=bash

  SENTRY_DSN=https://key@o0.ingest.sentry.io/0 perl -MSentry::SDK::Auto script.pl

  # For all perl processes of a cron job or a container
  export PERL5OPT=-MSentry::SDK::Auto

  # Or in the script
  use Sentry::SDK::Auto;

=for highlighter language=perl

=head1 DESCRIPTION

Loading it calls L<Sentry::SDK/"init"> without options: the DSN, release,
environment and the other options available as C<SENTRY_*> environment
variables (see L<Sentry::SDK/"init">) come from the environment. Without
C<SENTRY_DSN> the SDK stays off.

Scripts get their uncaught exceptions reported (see
L<Sentry::Integration::DieHandler>) without a code change, including those
of compiling the script, e.g. a missing module, as C<-M> loads this module
before the script is compiled. Captured events are sent before the process
exits.

A die handler the script installs while it is compiled (e.g. C<use
CGI::Carp qw(fatalsToBrowser)>, C<-MCarp::Always>) runs after the SDK's,
which is put in front of it once the script is compiled. Handlers installed
later replace the SDK's (see L<Sentry::Integration::DieHandler>).

Perl ignores C<PERL5OPT> in taint mode (C<-T>); there, load it in the script.
Set in C<PERL5OPT>, it is loaded by every perl process (including tools like
C<prove> or C<cpanm>) and costs each of them the start of the SDK; the
SDK's own sender processes run without it.

A later C<init> of the application, e.g. by L<Mojolicious::Plugin::SentrySDK>
with options, replaces this initialization.

=cut
