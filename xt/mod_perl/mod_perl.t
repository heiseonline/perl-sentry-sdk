use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Sentry::Integration::ModPerl in a real Apache 2.4 with mod_perl 2 and the
# prefork MPM, sending to a local HTTP sink. Run it in the container of
# .github/ci/mod_perl (see its Dockerfile), or anywhere Debian's apache2 and
# libapache2-mod-perl2 are installed:
#
#   SENTRY_TEST_MOD_PERL=1 prove -v xt/mod_perl/mod_perl.t

use Cwd            qw(abs_path);
use File::Basename qw(dirname);
use File::Temp     qw(tempdir);
use HTTP::Tiny;
use IO::Socket::INET;
use IO::Uncompress::Gunzip qw(gunzip);
use JSON::PP;
use POSIX ();
use Test::More;
use Time::HiRes qw(time sleep);

use constant {
  APACHE      => $ENV{APACHE_BINARY}  // '/usr/sbin/apache2',
  MODULES     => $ENV{APACHE_MODULES} // '/usr/lib/apache2/modules',
  SINK_DELAY  => 0.5,    # seconds the sink takes to answer
  WAIT_EVENTS => 15,
};

plan skip_all => 'set SENTRY_TEST_MOD_PERL=1 to run against a real mod_perl'
  if !$ENV{SENTRY_TEST_MOD_PERL};
plan skip_all => APACHE . ' not found' if !-x APACHE;

my $here = abs_path(dirname(__FILE__));
my $lib  = abs_path("$here/../../lib");
my $dir  = tempdir(CLEANUP => 1);
chmod 0755, $dir or die "$dir: $!";

# Written by the server's user
my $cleanup_log = "$dir/cleanup.log";
open my $touch, '>', $cleanup_log or die "$cleanup_log: $!";
close $touch;
chmod 0666, $cleanup_log or die "$cleanup_log: $!";
my $json = JSON::PP->new->canonical;

my ($sink_port, $sink_file, $sink_pid) = start_sink();
my ($port, $plain_port, $parents_main_port, $parent_port, $explicit_port,
  $dead_port)
  = free_ports(6);
write_from_template("$here/$_.in" => "$dir/$_", SINK_PORT => $sink_port)
  for qw(startup.pl vhost-startup.pl);
write_from_template(
  "$here/$_.in"     => "$dir/$_",
  DIR               => $dir,
  HERE              => $here,
  LIB               => $lib,
  MODULES           => MODULES,
  PORT              => $port,
  PLAIN_PORT        => $plain_port,
  PARENTS_MAIN_PORT => $parents_main_port,
  PARENT_PORT       => $parent_port,
  EXPLICIT_PORT     => $explicit_port,
  DEAD_PORT         => $dead_port,
  USER              => $> == 0 ? "User www-data\nGroup www-data" : '',
) for qw(httpd.conf httpd-parents.conf);
start_apache($_) for qw(httpd httpd-parents);

my $http = HTTP::Tiny->new(agent => 'test', timeout => 10, keep_alive => 0);
my $base = "http://127.0.0.1:$port";
my $seen = 0;

subtest 'a Registry script gets a root span named after its path' => sub {
  my $res = $http->get("$base/registry/hello.pl");
  is $res->{status}, 200;

  is_deeply summaries(1),
    [{
      type        => 'root_span',
      name        => 'GET /registry/hello.pl',
      source      => 'url',
      status      => 'ok',
      status_code => 200,
      user        => undef,
      release     => 'mod_perl-test',
      request     => {
        url     => "$base/registry/hello.pl",
        method  => 'GET',
        headers => { host => ["127.0.0.1:$port"], 'user-agent' => ['test'] },
      },
    }];
};

subtest 'events are sent after the response' => sub {
  my $started = time;
  my $res     = $http->get("$base/registry/hello.pl?capture=first&user=jane");
  my $took    = time - $started;
  my $events  = summaries(2);

  is_deeply [
    $res->{status},
    $took < SINK_DELAY ? 'before sending' : "after $took s",
    [map { [$_->{type}, $_->{message}, $_->{user}] } $events->@*]
    ],
    [
      200,
      'before sending',
      [
        ['event',     'hello first', { id => 'jane' }],
        ['root_span', undef,         { id => 'jane' }],
      ]
    ];
};

subtest 'requests of the same process keep their data apart' => sub {
  $http->get("$base/registry/hello.pl?user=jane");
  $http->get("$base/registry/hello.pl?capture=second");
  my $events = summaries(3);

  is_deeply [map { [$_->{type}, $_->{message}, $_->{user}] } $events->@*],
    [
      ['root_span', undef,          { id => 'jane' }],
      ['event',     'hello second', undef],
      ['root_span', undef,          undef],
    ];
};

subtest 'a dying Registry script is captured' => sub {
  my $res = $http->get("$base/registry/dies.pl");

  is_deeply [
    $res->{status},
    map { [$_->{type}, $_->{message}, $_->{mechanism}, $_->{status}] }
      summaries(2)->@*
    ],
    [
      500,
      ['event',     'registry script died', 'auto.http.mod_perl', undef],
      ['root_span', undef,                  undef,                'error'],
    ];
};

subtest 'a PerlRun script gets a root span' => sub {
  $http->get("$base/perlrun/hello.pl?capture");

  is_deeply [map { [$_->{type}, $_->{name}, $_->{message}] }
      summaries(2)->@*],
    [
      ['event',     'GET /perlrun/hello.pl', 'perlrun'],
      ['root_span', 'GET /perlrun/hello.pl', undef],
    ];
};

subtest 'a CGI::Application without the plugin adopts the request' => sub {
  $http->get("$base/registry/app.pl");
  $http->get("$base/registry/app.pl?rm=fails");
  my @summaries = summaries(3)->@*;

  is_deeply [
    (
      map { [
        $_->{type}, $_->{name}, $_->{source}, $_->{mechanism}, $_->{status}
      ] } @summaries
    ),
    $summaries[0]{request},
    ],
    [
      ['root_span', 'GET My::App#show', 'component', undef,              'ok'],
      ['event', 'GET My::App#fails', undef, 'auto.http.cgi_application', undef],
      ['root_span', 'GET My::App#fails', 'component', undef, 'error'],
      {
        url     => "$base/registry/app.pl",
        method  => 'GET',
        headers => { host => ["127.0.0.1:$port"], 'user-agent' => ['test'] },
      },
    ];
};

subtest 'exit in a CGI::Application run mode is captured once' => sub {
  my $res = $http->get("$base/registry/app.pl?rm=exits");

  is_deeply [
    $res->{status},
    map { [$_->{type}, $_->{mechanism}, $_->{status}] } summaries(2)->@*
    ],
    [
      500,
      ['event',     'auto.http.cgi_application', undef],
      ['root_span', undef,                       'error'],
    ];
};

subtest 'a handler of its own gets a root span' => sub {
  $http->get("$base/handler");
  $http->get("$base/handler/dies");

  is_deeply [map { [$_->{type}, $_->{name}, $_->{message}, $_->{status}] }
      summaries(3)->@*],
    [
      ['root_span', 'GET /handler',      undef,          'ok'],
      ['event',     'GET /handler/dies', 'handler died', undef],
      ['root_span', 'GET /handler/dies', undef,          'error'],
    ];
};

subtest 'an internal redirect ends with the status of its target' => sub {
  my $res = $http->get("$base/handler/redirect");

  is_deeply [
    $res->{status},
    map { [$_->{type}, $_->{name}, $_->{message}, $_->{status}] }
      summaries(2)->@*
    ],
    [
      500,
      ['event',     'GET /handler/redirect', 'registry script died', undef],
      ['root_span', 'GET /handler/redirect', undef,                  'error'],
    ];
};

subtest 'an error page ends with the status and error of the failure' => sub {
  my $res = $http->get("$base/handler/error-page");

  is_deeply [
    $res->{status},
    $res->{content},
    map { [$_->{type}, $_->{name}, $_->{message}, $_->{status}] }
      summaries(2)->@*
    ],
    [
      500, "hello\n",
      ['event',     'GET /handler/error-page', 'handler died', undef],
      ['root_span', 'GET /handler/error-page', undef,          'error'],
    ];
};

subtest 'an error the handler captured itself is captured once' => sub {
  my $res = $http->get("$base/handler/captures");

  is_deeply [
    $res->{status},
    map { [$_->{type}, $_->{message}, $_->{mechanism}] } summaries(2)->@*
    ],
    [500, ['event', 'reported', 'generic'], ['root_span', undef, undef],];
};

# mod_proxy notes why the backend failed in error-notes, too
subtest 'errors of other modules are left to them' => sub {
  my $res = $http->get("$base/proxied");

  is_deeply [
    $res->{status},
    map { [$_->{type}, $_->{name}, $_->{status}] } summaries(1)->@*
    ],
    [503, ['root_span', 'GET /proxied', 'error']];
};

subtest 'a virtual host sharing the main interpreter is traced' => sub {
  $http->get("http://127.0.0.1:$plain_port/registry/hello.pl");

  is_deeply [map { [$_->{type}, $_->{name}, $_->{release}] }
      summaries(1)->@*],
    [['root_span', 'GET /registry/hello.pl', 'mod_perl-test']];
};

subtest 'a virtual host initializing its own interpreter in <Perl>' => sub {
  my $res = $http->get("http://127.0.0.1:$parent_port/perlrun/hello.pl");

  is_deeply [
    $res->{content},
    [map { [$_->{type}, $_->{name}, $_->{release}] } summaries(1)->@*],
    [wait_for_lines($cleanup_log)],
    ],
    [
      "hello\n",
      [['root_span', 'GET /perlrun/hello.pl', 'vhost-test']],
      ['/perlrun/hello.pl traced']
    ];
};

subtest 'the main server of virtual hosts with their own Perl answers' => sub {
  my $res
    = $http->get("http://127.0.0.1:$parents_main_port/perlrun/hello.pl");

  is $res->{content}, "hello\n";
};

subtest 'a virtual host naming the handler in its configuration' => sub {
  $http->get("http://127.0.0.1:$explicit_port/perlrun/hello.pl?capture");

  is_deeply [map { [$_->{type}, $_->{message}, $_->{release}] }
      summaries(2)->@*],
    [['event', 'perlrun', 'vhost-test'], ['root_span', undef, 'vhost-test'],];
};

# Like sentry-python: the status of the response, not that the client left.
# Writing to the closed connection fails the handler.
subtest 'a request the client aborted keeps the status of its response' => sub {
  my $socket = IO::Socket::INET->new("127.0.0.1:$port") or die $!;
  print {$socket} "GET /handler/slow HTTP/1.1\r\nHost: localhost\r\n\r\n";
  close $socket;

  is_deeply [map { [$_->{type}, $_->{name}, $_->{status}, $_->{status_code}] }
      summaries(1)->@*], [['root_span', 'GET /handler/slow', 'error', 500]];
};

subtest 'a graceful restart keeps the requests traced' => sub {
  for my $name (qw(httpd httpd-parents)) {
    system(APACHE, '-f', "$dir/$name.conf", '-k', 'graceful') == 0
      or die 'graceful restart failed';
  }
  sleep 1;
  my $deadline = time + 10;
  sleep 0.1
    until $http->get("$base/registry/hello.pl")->{status} == 200
    || time > $deadline;

  $http->get("http://127.0.0.1:$parent_port/perlrun/hello.pl");
  $http->get("http://127.0.0.1:$explicit_port/perlrun/hello.pl");

  is_deeply [map { [$_->{type}, $_->{name}, $_->{release}] }
      summaries(3)->@*],
    [
      ['root_span', 'GET /registry/hello.pl', 'mod_perl-test'],
      ['root_span', 'GET /perlrun/hello.pl',  'vhost-test'],
      ['root_span', 'GET /perlrun/hello.pl',  'vhost-test'],
    ];
};

# Without module, as all scripts share the handler class: Sentry groups
# them by file. The function names the handler class, not the script's
# path, which changes with every deploy directory.
subtest 'errors of Registry scripts carry their stack trace' => sub {
  $http->get("$base/registry/dies.pl");
  my ($event) = grep { $_->{type} eq 'event' } summaries(2)->@*;

  is_deeply [map { [$_->{module}, $_->{function}] }
    grep { ($_->{filename} // '') =~ m{dies\.pl\z} } $event->{frames}->@*],
    [[undef, 'ModPerl::ROOT::ModPerl::Registry::handler']];
};

subtest 'the server logged no errors of the SDK' => sub {
  my @errors = grep {/Sentry|Integration failed|failed to resolve handler/}
    map { read_lines(error_log($_)) } qw(httpd httpd-parents);
  is_deeply \@errors, [];
};

stop_apache($_) for qw(httpd httpd-parents);
kill 'TERM', $sink_pid;
waitpid $sink_pid, 0;
done_testing;

# The events and root spans the sink received after those seen so far;
# waits for $count of them
sub summaries ($count) {
  my $deadline = time + WAIT_EVENTS;
  my @summaries;
  while (1) {
    @summaries
      = map { summary($_) } map { envelope_items($_) } read_lines($sink_file);
    last if @summaries >= $seen + $count || time > $deadline;
    sleep 0.1;
  }
  my @new = @summaries[$seen .. $#summaries];
  $seen = @summaries;
  return \@new;
}

# Of an event, or of each root span in a span item; other items (and the
# children of root spans) are left out
sub summary ($item) {
  my $payload = $item->{payload};
  return
    map  { root_span_summary($_) }
    grep { $_->{is_segment} } $payload->{items}->@*
    if $item->{type} eq 'span';
  return () if $item->{type} ne 'event';

  my $exception
    = $payload->{exception} ? $payload->{exception}{values}[-1] : {};
  return {
    type      => 'event',
    name      => $payload->{transaction},
    message   => $payload->{message} // $exception->{value},
    mechanism => $exception->{mechanism}{type},
    user      => $payload->{user},
    release   => $payload->{release},
    request   => $payload->{request},
    frames    => $exception->{stacktrace}{frames} // [],
  };
}

sub root_span_summary ($span) {
  my %attributes = map { ($_ => $span->{attributes}{$_}{value}) }
    keys $span->{attributes}->%*;
  my %headers
    = map { /\Ahttp\.request\.header\.(.+)/ ? ($1 => $attributes{$_}) : () }
    keys %attributes;
  return {
    type        => 'root_span',
    name        => $span->{name},
    source      => $attributes{'sentry.segment.name.source'},
    status      => $span->{status},
    status_code => $attributes{'http.response.status_code'},
    user        => defined $attributes{'user.id'}
    ? { id => $attributes{'user.id'} }
    : undef,
    release => $attributes{'sentry.release'},
    request => {
      url     => $attributes{'url.full'},
      method  => $attributes{'http.request.method'},
      headers => \%headers,
    },
  };
}

sub envelope_items ($line) {
  my @lines = split /\n/, $json->decode($line)->{body};
  shift @lines;    # the envelope header
  my @items;
  while (my ($header, $payload) = splice @lines, 0, 2) {
    my $type = $json->decode($header)->{type};
    push @items, { type => $type, payload => $json->decode($payload) };
  }
  return @items;
}

# The cleanup handler of the location runs after the SDK's, which sends
sub wait_for_lines ($file) {
  my $deadline = time + WAIT_EVENTS;
  sleep 0.1 until read_lines($file) || time > $deadline;
  return read_lines($file);
}

sub read_lines ($file) {
  open my $fh, '<', $file or return ();
  return map { chomp; $_ } <$fh>;
}

sub write_from_template ($from, $to, %values) {
  my $text = join "\n", read_lines($from);
  $text =~ s/\@(\w+)\@/$values{$1} \/\/ die "no value for $1"/ge;
  open my $fh, '>', $to or die "$to: $!";
  print {$fh} "$text\n";
  close $fh or die "$to: $!";
  return;
}

sub free_ports ($count) {
  my @sockets = map {
    IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1')
      or die "no free port: $!"
  } 1 .. $count;
  return map { $_->sockport } @sockets;
}

# Records every envelope it gets, answering after SINK_DELAY seconds: a
# client that waited for it would notice
sub start_sink () {
  my $server = IO::Socket::INET->new(
    Listen    => 10,
    LocalAddr => '127.0.0.1',
    ReuseAddr => 1
  ) or die "sink: $!";
  my $file = "$dir/envelopes.jsonl";
  open my $touch, '>', $file or die "$file: $!";
  close $touch;

  my $pid = fork // die "fork: $!";
  return ($server->sockport, $file, $pid) if $pid;

  while (my $client = $server->accept) {
    my %headers;
    my $request_line = <$client>;
    while (defined(my $line = <$client>)) {
      last if $line =~ /\A\r?\n\z/;
      $headers{ lc $1 } = $2 if $line =~ /\A([^:]+):\s*(.*?)\r?\n\z/;
    }
    read $client, my $body, $headers{'content-length'} // 0;
    gunzip(\$body => \my $plain)
      if ($headers{'content-encoding'} // '') eq 'gzip';

    open my $out, '>>', $file or die "$file: $!";
    print {$out} $json->encode({ body => $plain // $body }), "\n";
    close $out;

    sleep SINK_DELAY;
    print {$client}
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
    close $client;
  }
  POSIX::_exit(0);
}

# $name: of the configuration, httpd or httpd-parents
sub start_apache ($name) {
  my $log = error_log($name);
  my ($listen)
    = map { /\AListen (\S+)/ ? $1 : () } read_lines("$dir/$name.conf");
  system(APACHE, '-f', "$dir/$name.conf", '-k', 'start') == 0
    or BAIL_OUT('apache did not start: ' . join '', read_lines($log));

  # Started once it answers
  my $deadline = time + 10;
  until (IO::Socket::INET->new($listen)) {
    BAIL_OUT('apache does not answer: ' . join "\n", read_lines($log))
      if time > $deadline;
    sleep 0.1;
  }
  return;
}

sub stop_apache ($name) {
  system(APACHE, '-f', "$dir/$name.conf", '-k', 'stop');
  my $deadline = time + 10;
  sleep 0.1 while -e "$dir/$name.pid" && time < $deadline;
  return;
}

sub error_log ($name) {
  return "$dir/" . ($name =~ s/httpd/error/r) . '.log';
}
