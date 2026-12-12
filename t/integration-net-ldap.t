use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'Net::LDAP not installed' if !eval { require Net::LDAP; 1 };
}

use Local::FakeServer;
use Local::Mock     qw(stub);
use Local::Client   qw(init_db_client);
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes   qw(fresh_scopes);
use Sentry::Integration::NetLDAP;
use Sentry::Scope;
use Sentry::Transport::Memory;

Sentry::Integration::NetLDAP->new->setup_once;

my $server = Local::FakeServer->ldap;

# Spans are sent to memory, as with Sentry::Test
sub client (%options) {
  init_db_client(
    traces_sample_rate => 1,
    transport          => Sentry::Transport::Memory->new,
    %options
  );
  return;
}

# The spans of the root, in the order they ended
sub children ($root) {
  return
    grep { ($_->{parent_span_id} // '') eq $root->span_id } sent_spans()->@*;
}

describe 'Sentry::Integration::NetLDAP' => sub {
  my ($span, $ldap);

  before each => sub {
    fresh_scopes();
    client();
    $span = start_root_span();
    $ldap = Net::LDAP->new('127.0.0.1', port => $server->port, timeout => 5)
      or die "Cannot connect: $@";
  };

  my $recorded = sub {
    return [map { [$_->{name}, $_->{status}] } children($span)];
  };

  it 'records operations, without values or passwords by default' => sub {
    $ldap->bind('cn=admin,dc=example,dc=com', password => 'secret');
    my $search = $ldap->search(
      base   => 'ou=people,dc=example,dc=com',
      scope  => 'one',
      filter => '(&(uid=jane)(mail=*)(cn=Ja\29ne*))',
      attrs  => ['cn'],
    );
    $ldap->add('uid=john,ou=people,dc=example,dc=com',
      attrs => [cn => 'John']);
    $ldap->modify('uid=john,ou=people,dc=example,dc=com',
      replace => { cn => 'Johnny' });
    $ldap->compare(
      'uid=john,ou=people,dc=example,dc=com',
      attr  => 'cn',
      value => 'Johnny'
    );
    $ldap->moddn('uid=john,ou=people,dc=example,dc=com', newrdn => 'uid=jo');
    $ldap->delete('uid=jo+cn=Jo\,hn,ou=people,dc=example,dc=com');

    is_deeply [$search->count, $recorded->()],
      [
        1,
        [
          ['bind cn=*,dc=example,dc=com', 'ok'],
          [
              'search ou=people,dc=example,dc=com scope=one'
            . ' (&(uid=?)(mail=*)(cn=?))',
            'ok'
          ],
          ['add uid=*,ou=people,dc=example,dc=com',         'ok'],
          ['modify uid=*,ou=people,dc=example,dc=com',      'ok'],
          ['compare uid=*,ou=people,dc=example,dc=com',     'ok'],
          ['moddn uid=*,ou=people,dc=example,dc=com',       'ok'],
          ['delete uid=*+cn=*,ou=people,dc=example,dc=com', 'ok'],
        ]
      ];
  };

  it 'masks filters without outer parentheses or not parsed' => sub {
    $ldap->search(base => 'dc=example,dc=com', filter => $_)
      for 'uid=jane', '&(uid=jane)(cn=J*)', '(uid=jane', '(cn=a)b=c)';

    is_deeply [map { $_->{name} } children($span)],
      [
        'search dc=example,dc=com (uid=?)',
        'search dc=example,dc=com (&(uid=?)(cn=?))',
        'search dc=example,dc=com ?',
        'search dc=example,dc=com ?',
      ];
  };

  it 'records the server and the result' => sub {
    $ldap->search(base => 'dc=example,dc=com', filter => '(uid=jane)');

    is_deeply attributes_of((children($span))[0]),
      {
        'db.system.name'            => 'ldap',
        'db.operation.name'         => 'search',
        'db.query.text'             => 'search dc=example,dc=com (uid=?)',
        'server.address'            => '127.0.0.1',
        'server.port'               => $server->port,
        'db.response.status_code'   => '0',
        'db.response.returned_rows' => 1,
      };
  };

  # Span names are not scrubbed on the server
  it 'records values with send_default_pii, not in names' => sub {
    client(send_default_pii => 1);
    $ldap->bind('cn=admin,dc=example,dc=com', password => 'secret');
    $ldap->search(base => 'dc=example,dc=com', filter => '(uid=jane)');

    my @texts = (
      'bind cn=admin,dc=example,dc=com',
      'search dc=example,dc=com (uid=jane)'
    );
    is_deeply [
      [
        map { [$_->{name}, $_->{attributes}{'db.query.text'}] }
          children($span)
      ],
      [
        map { $_->{message} }
          Sentry::Scope->get_isolation_scope->breadcrumbs->@*
      ],
      ],
      [
        [
          ['bind cn=*,dc=example,dc=com',      $texts[0]],
          ['search dc=example,dc=com (uid=?)', $texts[1]],
        ],
        \@texts,
      ];
  };

  # Spec: foundations/data-scrubbing/#parameterization-in-the-sdk
  it 'leaves the masked operation as it is' => sub {
    $ldap->search(
      base   => 'ou=Basic dXNlcjpwYXNz,dc=example,dc=com',
      filter => '(uid=jane)'
    );

    my $text = 'search ou=Basic dXNlcjpwYXNz,dc=example,dc=com (uid=?)';
    is_deeply [map { [$_->{name}, $_->{attributes}{'db.query.text'}] }
        children($span)], [[$text, $text]];
  };

  it 'names the code of slow operations' => sub {
    client(enable_db_query_source => 1, db_query_source_threshold_ms => 0);
    my %query = (base => 'dc=example,dc=com', filter => '(uid=jane)');
    my $line  = __LINE__, $ldap->search(%query);

    my %data = attributes_of((children($span))[0])->%*;
    my %code = map { ($_ => $data{$_}) } grep {/^code\./} keys %data;
    is_deeply \%code,
      {
        'code.file.path'     => 't/integration-net-ldap.t',
        'code.line.number'   => $line,
        'code.function.name' => 'main::__ANON__',
      };
  };

  it 'marks failed operations' => sub {
    my $result
      = $ldap->bind('cn=admin,dc=example,dc=com', password => 'wrong');

    is_deeply [$result->code, $recorded->()],
      [49, [['bind cn=*,dc=example,dc=com', 'error']]];
  };

  it 'ends without the result of a message that has no code' => sub {
    stub('Net::LDAP::Message', 'code', sub ($) {undef});
    $ldap->search(base => 'dc=example,dc=com', filter => '(uid=jane)');

    is_deeply [map { [$_->{status}, sort keys attributes_of($_)->%*] }
        children($span)],
      [[
        'ok',             'db.operation.name',
        'db.query.text',  'db.system.name',
        'server.address', 'server.port'
      ]];
  };

  it 'adds breadcrumbs' => sub {
    $ldap->bind;

    is_deeply [map { [$_->{category}, $_->{message}] }
        Sentry::Scope->get_isolation_scope->breadcrumbs->@*],
      [['ldap', 'bind']];
  };

  it 'leaves asynchronous connections alone' => sub {
    my $async
      = Net::LDAP->new('127.0.0.1', port => $server->port, async => 1);
    $async->bind->sync;

    is_deeply $recorded->(), [];
  };
};

runtests;
