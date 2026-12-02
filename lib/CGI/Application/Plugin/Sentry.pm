package CGI::Application::Plugin::Sentry;
use Mojo::Base -base, -signatures;

use CGI::Application;
use HTTP::Status ':constants';
use Mojo::Util 'dumper';
use Sentry::DataScrubber;
use Sentry::SDK;
use Sys::Hostname 'hostname';

CGI::Application->add_callback(
  init => sub ($c, @args) {
    my $options = $c->param('sentry_options');
    Sentry::SDK->init($options);

    Sentry::Hub->get_current_hub()->reset();

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tags({ runtime => "Perl $]", server_name => hostname });
    });
  }
);

CGI::Application->add_callback(
  error => sub ($c, $error) {
    Sentry::SDK->capture_exception($error);
  }
);

CGI::Application->add_callback(
  prerun => sub ($c, $rm) {

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tags({ runtime => "Perl $]", runmode => $rm, });
    });

    Sentry::Hub->get_current_hub()->push_scope();

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->add_breadcrumb({ message => 'prerun' });
    });

    my $method           = $c->query->request_method;
    my $transaction_name = "$method $rm";
    my $transaction      = Sentry::SDK->start_transaction(
      {
        name    => $transaction_name,
        op      => 'http.server',
        request => _request_data($c->query),
      },
    );

    $c->param('__sentry__transaction', $transaction);

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_transaction_name($transaction_name);
      $scope->set_span($transaction);
    });
  }
);

CGI::Application->add_callback(
  postrun => sub ($c, $body_ref) {
    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->add_breadcrumb({ message => 'postrun' });
    });

    my $transaction = $c->param('__sentry__transaction');
    # Does anyone know how to get the HTTP respnose status code using $c?
    $transaction->set_http_status(HTTP_OK);
    $transaction->finish();

    Sentry::Hub->get_current_hub()->pop_scope();

    $c->param('__sentry__transaction', undef);
  }
);

sub _request_data ($query) {
  my $scrubber     = Sentry::DataScrubber->from_current_client;
  my %query_string = map { ($_ => _single_or_list([$query->url_param($_)])) }
    grep {defined} $query->url_param;
  my %body
    = ($query->request_method // 'GET') eq 'GET'
    ? ()
    : map { ($_ => _single_or_list([_multi_param($query, $_)])) } $query->param;
  my %headers = map { ($_ => $query->http($_)) } $query->http;

  return {
    url          => $scrubber->url($query->url(-path_info => 1)),
    method       => $query->request_method,
    query_string => $scrubber->params(\%query_string),
    data         => $scrubber->body(\%body),
    cookies      =>
      $scrubber->cookies({ map { ($_ => $query->cookie($_)) } $query->cookie }),
    headers => $scrubber->headers(\%headers),
    env     => $scrubber->env(\%ENV),
  };
}

# CGI warns about param() in list context since 4.08, multi_param() is newer
sub _multi_param ($query, $name) {
  return $query->can('multi_param')
    ? $query->multi_param($name)
    : $query->param($name);
}

sub _single_or_list ($values) {
  return $values->@* == 1 ? $values->[0] : $values;
}

1;

=encoding utf8

=head1 NAME

CGI::Application::Plugin::Sentry - Sentry plugin for CGI::Application

=head1 SYNOPSIS

=head1 DESCRIPTION

=head1 OPTIONS

=head1 METHODS

=head1 SEE ALSO

L<Sentry::SDK>.

=cut
