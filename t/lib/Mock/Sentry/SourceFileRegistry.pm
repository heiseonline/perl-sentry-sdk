package Mock::Sentry::SourceFileRegistry;
use Sentry::Internal::Base -base;

has requests => (is => 'lazy', default => sub { [] });

sub get_context_lines($self, $file, $line, $is_template, $scrubber) {
  push $self->requests->@*, {
    file => $file,
    line => $line,
    is_template => $is_template,
  };
  return {
    pre_context => 'pre context',
    context_line => 'context line',
    post_context => 'post context',
  };
}

1;
