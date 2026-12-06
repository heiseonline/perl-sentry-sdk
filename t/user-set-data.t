use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::SDK  ();
use Sentry::Test ();

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing:
# what the application sets itself is sent as it set it. What integrations
# collect is scrubbed when they collect it (t/instrumentation.t).

my $credentials = 'https://jane:hunter2@example.com/?token=abc';

describe 'Data the application sets' => sub {
  my $sentry;

  before each => sub {
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      traces_sample_rate   => 1,
    });
    $sentry = Sentry::Test->start;
  };

  after each => sub { Sentry::Test->stop };

  it 'keeps its breadcrumbs as they are' => sub {
    my %breadcrumb = (
      category => 'login',
      message  => "Fetched $credentials",
      data     => { password => 'hunter2', url => $credentials },
    );
    Sentry::SDK->add_breadcrumb({%breadcrumb});
    Sentry::SDK->capture_message('done');

    my ($sent) = $sentry->last_event->{breadcrumbs}{values}->@*;
    is_deeply {
      map { ($_ => $sent->{$_}) } keys %breadcrumb
    }, \%breadcrumb;
  };

  it 'keeps its messages as they are' => sub {
    Sentry::SDK->capture_message("Fetched $credentials");
    Sentry::SDK->capture_message('Fetched %s', [$credentials]);

    is_deeply [map { $_->{message} // $_->{logentry} } $sentry->events->@*],
      [
        "Fetched $credentials",
        {
          message   => 'Fetched %s',
          params    => [$credentials],
          formatted => "Fetched $credentials"
        },
      ];
  };

  it 'keeps a request it sets on an event as it is' => sub {
    my %request = (
      url          => $credentials,
      query_string => 'password=hunter2',
      headers      => { Authorization => 'Basic amFuZTpodW50ZXIy' },
      cookies      => 'sessionid=abc',
      data         => { password => 'hunter2' },
    );
    Sentry::SDK->capture_event({ message => 'done', request => {%request} });

    is_deeply $sentry->last_event->{request}, \%request;
  };

  it 'keeps the attributes it sets on spans as they are' => sub {
    my %attributes = (password => 'hunter2', 'url.full' => $credentials);
    my $span       = Sentry::SDK->start_span(
      { name => 'job', parent_span => undef, attributes => {%attributes} });
    $span->end;

    my $attributes = $sentry->last_root_span->{attributes};
    is_deeply {
      map { ($_ => $attributes->{$_}{value}) } keys %attributes
    }, \%attributes;
  };
};

runtests;
