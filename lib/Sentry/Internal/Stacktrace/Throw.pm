package Sentry::Internal::Stacktrace::Throw;
use Sentry::Internal::Base -base;

# A throw of an exception Sentry::Internal::Stacktrace::Registry knows. By
# its identity, others keep data of the throw (e.g.
# Sentry::Internal::ReportedExceptions): a new throw is a new object.

# In caller() layout, innermost first; with their variables, if taken
has frames    => (is => 'rw');
has variables => (is => 'rw');

# The message, by which a string is found again; undef for a reference
has message => (is => 'rw');

# What an integration found out about the exception's type, and what the
# message was made of (see the registry's record_type, record_wrapping)
has type    => (is => 'rw');
has wrapped => (is => 'rw');

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace::Throw - Internal: a throw the registry knows

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. See
C<Sentry::Internal::Stacktrace::Registry>.

=cut
