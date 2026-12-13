use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::NetFTP;
use File::Temp qw(tempdir);
use Local::LineServer;
use Local::Options qw(with_options);
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Net::FTP;
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Integration::NetFTP;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# Just enough FTP for the client, in passive mode
sub ftp_server() {
  return Local::LineServer->start(
    "220 Fake FTP\r\n",
    sub ($line, $client, $state) {
      my ($command, $argument) = $line =~ /\A(\w+) ?([^\r\n]*)/;
      $command = uc $command;

      return "331 Password required\r\n" if $command eq 'USER';
      return $argument eq 'secret'
        ? "230 Logged in\r\n"
        : "530 Login incorrect\r\n"
        if $command eq 'PASS';
      return "200 Type set\r\n" if $command eq 'TYPE';
      return $argument =~ /missing/
        ? "550 No such directory\r\n"
        : "250 Directory changed\r\n"
        if $command eq 'CWD';
      if ($command eq 'PASV') {
        $state->{data} = Local::LineServer->listen_data;
        my $port = $state->{data}[1];
        return sprintf "227 Entering Passive Mode (127,0,0,1,%d,%d)\r\n",
          $port >> 8,
          $port & 0xff;
      }
      if ($command =~ /\A(?:RETR|NLST|STOR)\z/) {
        print {$client} "150 Opening data connection\r\n";
        my $data = $state->{data}[0]->accept;
        if ($command eq 'STOR') {
          local $/;
          <$data>;
        } else {
          print {$data} $command eq 'NLST'
            ? "a.txt\r\nb.txt\r\n"
            : "content\r\n";
        }
        close $data;
        return "226 Transfer complete\r\n";
      }
      if ($command eq 'DELE') {
        $state->{deleted}++;
        return "250 Deleted\r\n";
      }
      return $state->{deleted}
        ? "250 Removed\r\n"
        : "550 Directory not empty\r\n"
        if $command eq 'RMD';
      if ($command eq 'QUIT') {
        print {$client} "221 Bye\r\n";
        return undef;
      }
      return "502 Not implemented\r\n";
    },
  );
}

# The spans of a span, in the order they ended (sequential siblings: as
# they started)
sub children($span, $spans = sent_spans()) {
  my $id = "@{[ ref $span ? $span->span_id : $span ]}";
  return grep { ($_->{parent_span_id} // '') eq $id } $spans->@*;
}

# Spans as [name, status, [children]]
sub tree($span, $spans = sent_spans()) {
  return [
    map { [$_->{name}, $_->{status}, tree($_->{span_id}, $spans)] } children(
      $span,
      $spans,
    ),
  ];
}

# Spans as [op, name, attributes, status, origin]
sub described(@spans) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        $_->{attributes}{'sentry.origin'},
      ]
    } @spans,
  ];
}

describe 'Sentry::Integration::NetFTP' => sub {
  my $clock;
  my ($server, $span, $server_data);

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    my $integration = Sentry::Integration::NetFTP->new;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        integrations => [$integration],
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $integration->setup_once;

    $span = start_root_span();
    $server = ftp_server();
    $server_data = {
      'server.address' => '127.0.0.1',
      'server.port' => $server->port,
    };
  };

  after each => sub { $clock->unfreeze };

  my $connect = sub () {
    return Net::FTP->new('127.0.0.1', Port => $server->port, Passive => 1);
  };
  my $breadcrumb = sub ($message, %fields) {
    return {
      timestamp => EPOCH,
      category => 'ftp',
      message => $message,
      data => $server_data,
      %fields,
    };
  };

  it 'records a session as spans and breadcrumbs' => sub {
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/upload.txt" or die $!;
    print {$fh} "data\n";
    close $fh;

    my $ftp = $connect->();
    my @results = (
      $ftp->login('user', 'secret'),
      $ftp->cwd('/pub'),
      [$ftp->ls],
      $ftp->get('report.csv', "$dir/report.csv"),
      $ftp->put("$dir/upload.txt"),
      $ftp->quit,
    );

    my @descriptions = (
      'connect',
      'login',
      'cwd /pub',
      'ls',
      'get report.csv',
      'put upload.txt',
      'quit',
    );
    is_deeply [\@results, described(children($span)), breadcrumbs()],
      [
        [1, 1, ['a.txt', 'b.txt'], "$dir/report.csv", 'upload.txt', 1],
        [
          map {
            ['file.ftp', $_, $server_data, 'ok', 'auto.file.net_ftp']
          } @descriptions,
        ],
        [map { $breadcrumb->($_) } @descriptions],
      ];
  };

  it 'records failures' => sub {
    my $ftp = $connect->();
    my @results = ($ftp->login('user', 'wrong'), $ftp->cwd('/missing'));

    is_deeply [\@results, tree($span), breadcrumbs()],
      [
        ['', ''],
        [
          ['connect', 'ok', []],
          ['login', 'error', []],
          ['cwd /missing', 'error', []],
        ],
        [
          $breadcrumb->('connect'),
          $breadcrumb->('login', level => 'error'),
          $breadcrumb->('cwd /missing', level => 'error'),
        ],
      ];
  };

  it 'records a connection that fails with the host as given' => sub {
    my $port = $server->port;
    undef $server;

    my $ftp = Net::FTP->new('127.0.0.1', Port => $port, Timeout => 2);

    is_deeply
      [
        $ftp,
        [map { [$_->{name}, attributes_of($_), $_->{status}] } children($span)],
      ],
      [
        undef,
        [
          [
            'connect',
            { 'server.address' => '127.0.0.1', 'server.port' => $port },
            'error',
          ],
        ],
      ];
  };

  it 'records the methods a method calls as its children' => sub {
    my $ftp = $connect->();
    $ftp->login('user', 'secret');

    my $removed = $ftp->rmdir('dir', 1);

    is_deeply [$removed, tree($span)->[2]],
      [
        1,
        [
          'rmdir dir',
          'ok',
          [
            ['ls dir', 'ok', []],
            ['delete dir/a.txt', 'ok', []],
            ['delete dir/b.txt', 'ok', []],
          ],
        ],
      ];
  };

  it 'masks ids and tokens in paths without send_default_pii' => sub {
    my $ftp = $connect->();
    my $path = '/exports/1234567/f3a9c2e1d4b5a6978877665544332211.csv';

    $ftp->cwd($path);
    my $client = Sentry::Scope->get_client;
    Sentry::Internal::Client::Cores->of($client)->send_buffered('span'); # each client buffers its own spans
    with_options($client, send_default_pii => 1);
    $ftp->cwd($path);

    is_deeply [map { $_->{name} } (children($span))[1, 2]],
      ['cwd /exports/*/*.csv', "cwd $path"];
  };

  it 'croaks at the caller on wrong arguments, as without the SDK' => sub {
    my $ftp = $connect->();
    my $error = eval {
      Fixture::NetFTP::change_directory_wrongly($ftp);
      1;
    }
      ? undef
      : $@;

    # The usage text differs between Net::FTP versions
    like $error,
      qr{\Ausage: \$ftp->cwd\(.*\) at \Q$INC{'Fixture/NetFTP.pm'}\E line 9\.\n\z};
  };
};

runtests;
