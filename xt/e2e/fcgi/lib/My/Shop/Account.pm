# CGI::Application under FastCGI that initializes the SDK through its plugin
# at the first request, as applications sharing a base class do. Reads
# MySQL, Memcached and Redis, renders with Template Toolkit and calls the
# Mojolicious frontend with LWP::UserAgent. With the profile "extended" also
# DBIx::Class, XML::LibXSLT, IPC::Cmd, Net::FTP, MIME::Lite, Net::LDAP,
# HTML::Template, SOAP::Lite, Graphics::Magick and Net::Amazon::S3, and
# packs exports with Archive::Zip. Sends
# logs, metrics, feedback and attachments.
package My::Shop::Account;

use strict;
use warnings;
use feature 'state';
use parent 'CGI::Application';

use Archive::Zip qw(:ERROR_CODES);

use CGI::Application::Plugin::Sentry;
use CGI::Application::Plugin::TT;
use DBI;
use Encode     ();
use File::Temp ();
use IPC::Cmd   ();
use JSON::PP   ();
use LWP::UserAgent;
use MIME::Lite;
use My::Shop::Avatar;
use My::Shop::Cache;
use My::Shop::Response;
use My::Shop::Schema;
use Net::Amazon::S3;
use Net::Amazon::S3::Vendor::Generic;
use Net::FTP;
use Net::LDAP;
use Net::LDAP::Util ();
use Redis;
use Scalar::Util qw(blessed);
use SOAP::Lite;
use Sentry::SDK;
use Template;
use XML::LibXML;
use XML::LibXSLT;

my $frontend = 'http://web';

my $template = Template->new(INCLUDE_PATH => '/app/fcgi/templates');

sub cgiapp_init {
  my ($self) = @_;
  # DSN, release and environment come from the service's environment
  $self->param(sentry_options => { traces_sample_rate => 1 });
  $self->tt_include_path('/app/fcgi/templates');
  $self->tmpl_path('/app/fcgi/templates');
  $self->error_mode('error_page');
}

sub setup {
  my ($self) = @_;
  $self->mode_param('rm');
  $self->run_modes(
    customer  => 'customer',
    profile   => 'profile',
    redeem    => 'redeem',
    recycle   => 'recycle',
    catalog   => 'catalog',
    invoice   => 'invoice',
    order     => 'order',
    history   => 'history',
    statement => 'statement',
    staff     => 'staff',
    quote     => 'quote',
    feedback  => 'feedback',
    login     => 'login',
    avatar    => 'avatar',
    export    => 'export',
    AUTOLOAD  => 'not_found',
  );
}

sub cgiapp_prerun {
  my ($self) = @_;
  my $run = $self->query->http('X-E2E-Run');
  Sentry::SDK->set_tag(e2e_run => $run) if $run;
}

sub cache { state $cache = My::Shop::Cache->new('account') }
sub redis { state $redis = Redis->new(server => 'redis:6379') }

sub dbh {
  DBI->connect_cached('dbi:mysql:database=shop;host=mysql',
    'shop', 'shop', { RaiseError => 1 });
}

sub frontend {
  my ($self, $path) = @_;
  return LWP::UserAgent->new(timeout => 5)
    ->get("$frontend$path",
      'X-E2E-Run' => $self->query->http('X-E2E-Run') // '');
}

sub render {
  my ($self, $name, $vars) = @_;
  $template->process($name, $vars, \my $html) or die $template->error . "\n";
  return $html;
}

sub customer {
  my ($self)   = @_;
  my $id       = $self->query->param('id');
  my $customer = $self->cache->get_or_create(
    "customer:$id",
    600,
    sub {
      $self->dbh->selectrow_hashref(
        'SELECT id, name FROM customers WHERE id = ?',
        undef, $id)
        or die "no customer $id\n";
    }
  );
  $self->redis->incr("customer:views:$id");
  my $loyalty = $self->frontend("/loyalty/$id");
  die 'loyalty: ' . $loyalty->status_line . "\n" unless $loyalty->is_success;
  return $self->render(
    'customer.tt',
    {
      customer => $customer,
      loyalty  => JSON::PP::decode_json($loyalty->content)
    }
  );
}

sub profile {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my $orders
    = $self->dbh->selectall_arrayref(
      'SELECT id, total FROM orders WHERE customer_id = ? ORDER BY id',
      { Slice => {} }, $id);
  $self->redis->incr("profile:views:$id");
  my $recommendations = $self->cache->get_or_create(
    "recommendations:$id",
    600,
    sub {
      my $response = $self->frontend("/recommendations/$id");
      die 'recommendations: ' . $response->status_line . "\n"
        unless $response->is_success;
      JSON::PP::decode_json($response->content);
    }
  );
  return $self->render('profile.tt',
    { orders => $orders, recommendations => $recommendations });
}

sub redeem {
  my ($self) = @_;
  my $voucher = $self->frontend('/vouchers/' . $self->query->param('code'));
  die 'voucher service: ' . $voucher->status_line . "\n"
    unless $voucher->is_success;
  return 'redeemed';
}

# Names the transaction after the product kind it served
sub catalog {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my $kind
    = $self->dbh->selectrow_array('SELECT kind FROM products WHERE id = ?',
      undef, $id)
    or die "no product $id\n";
  Sentry::SDK->configure_scope(sub {
    my ($scope) = @_;
    $scope->set_tag(product_kind => $kind);
    $scope->set_transaction_name($self->query->request_method . " $kind");
  });
  die "$kind is out of stock\n" if $kind eq 'Music';
  return $self->render('catalog.tt', { kind => $kind });
}

# Rendered through CGI::Application::Plugin::TT; the template is broken
sub invoice {
  my ($self) = @_;
  return $self->tt_process('invoice.tt', { id => $self->query->param('id') });
}

# Beyond the common stack, with the profile "extended"

# A customer's statement: read through DBIx::Class, transformed with XSLT,
# compressed by gzip, uploaded by FTP and mailed
sub statement {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my $customer
    = My::Shop::Schema->connect_shop->resultset('Customer')->find($id)
    or die My::Shop::Response::NotFound->new(what => "customer $id");
  my $xml  = XML::LibXML::Document->new('1.0', 'UTF-8');
  my $root = $xml->createElement('statement');
  $root->setAttribute(customer => $customer->name);
  for my $order ($customer->orders->search({}, { order_by => 'id' })->all) {
    my $element = $xml->createElement('order');
    $element->setAttribute($_ => $order->$_) for qw(id total);
    $root->appendChild($element);
  }
  $xml->setDocumentElement($root);
  state $stylesheet = XML::LibXSLT->new->parse_stylesheet_file(
    '/app/fcgi/templates/statement.xsl');
  my $html = $stylesheet->output_as_chars($stylesheet->transform($xml));

  my $file = File::Temp->new(SUFFIX => '.html');
  print {$file} Encode::encode('UTF-8', $html);
  close $file;
  # IPC::Open3 duplicates STDIN, which FCGI ties to the request
  local *STDIN;
  open STDIN, '<', '/dev/null' or die "/dev/null: $!\n";
  my ($ok, $error) = IPC::Cmd::run(command => ['gzip', '-kf', $file->filename]);
  die "gzip: $error\n" unless $ok;
  my $ftp = Net::FTP->new('ftp', Passive => 1, Timeout => 5) or die "ftp: $@\n";
  $ftp->login('shop', 'shop') or die 'ftp: ' . $ftp->message;
  $ftp->binary;
  $ftp->put($file->filename . '.gz', "statement-$id.html.gz")
    or die 'ftp: ' . $ftp->message;
  $ftp->quit;
  unlink $file->filename . '.gz';

  MIME::Lite->new(
    From    => 'shop@example.com',
    To      => 'customer@example.com',
    Subject => 'Your statement',
    Type    => 'text/html; charset=UTF-8',
    Data    => Encode::encode('UTF-8', $html),
  )->send('smtp', 'mail', Port => 1025, Timeout => 5)
    or die "mail failed\n";
  return $html;
}

# A member of staff from the directory, rendered with HTML::Template
sub staff {
  my ($self) = @_;
  my $uid    = $self->query->param('uid');
  my $ldap   = Net::LDAP->new('ldap', timeout => 5) or die "ldap: $@\n";
  $ldap->bind;
  my $result = $ldap->search(
    base   => 'ou=people,dc=example,dc=com',
    filter => '(uid=' . Net::LDAP::Util::escape_filter_value($uid) . ')'
  );
  die 'ldap: ' . $result->error . "\n" if $result->code;
  my $person = $result->shift_entry
    or die My::Shop::Response::NotFound->new(what => "staff $uid");
  my $template = $self->load_tmpl('staff.html');
  $template->param(
    name       => $person->get_value('cn'),
    mail       => $person->get_value('mail'),
    department => $person->get_value('departmentNumber'),
    classes    =>
      [map { { class => $_ } } sort $person->get_value('objectClass')]
  );
  return $template->output;
}

# A login against the directory: a wrong password is an answer, no error
sub login {
  my ($self) = @_;
  my $uid    = $self->query->param('uid');
  my $ldap   = Net::LDAP->new('ldap', timeout => 5) or die "ldap: $@\n";
  my $result = $ldap->bind(
    'uid='
      . Net::LDAP::Util::escape_dn_value($uid)
      . ',ou=people,dc=example,dc=com',
    password => scalar $self->query->param('password')
  );
  return 'welcome' if !$result->code;
  $self->header_add(-status => '401 Unauthorized');
  return 'login failed';
}

# A quote with the tax rate from the partner's SOAP service
sub quote {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my $total
    = $self->dbh->selectrow_array('SELECT total FROM orders WHERE id = ?',
      undef, $id) // die My::Shop::Response::NotFound->new(what => "order $id");
  my $soap = SOAP::Lite->new(
    proxy => 'http://backend:5000/soap/tax',
    ns    => 'urn:Example/Tax'
  );
  # Its transport is an LWP::UserAgent
  $soap->transport->default_header(
    'X-E2E-Run' => $self->query->http('X-E2E-Run') // '');
  my $rate = $soap->call(rate => SOAP::Data->name(country => 'DE'))->result;
  return sprintf 'order %d: %.2f incl. %d%% tax', $id,
    $total * (1 + $rate / 100), $rate;
}

# Answers what a run mode dies with on purpose; anything else fails the
# request in the FastCGI loop
sub storage {
  state $s3 = Net::Amazon::S3->new(
    vendor => Net::Amazon::S3::Vendor::Generic->new(
      host                 => 'storage:9000',
      use_https            => 0,
      use_virtual_host     => 0,
      authorization_method => 'Net::Amazon::S3::Signature::V4',
      default_region       => 'us-east-1',
    ),
    aws_access_key_id     => 'shop',
    aws_secret_access_key => 'e2e-secret-storage',
    retry                 => 0,
  );
}

# The customer's avatar from the upload, the default one missing: images,
# the database and the storage in one request
sub avatar {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my ($name)
    = $self->dbh->selectrow_array('SELECT name FROM customers WHERE id = ?',
      undef, $id);

  my $upload = File::Temp->new(SUFFIX => '.png');
  my $drawn  = Graphics::Magick->new(size => '64x64');
  $drawn->Read('xc:white');
  $drawn->Write(filename => $upload->filename);

  my $avatar = My::Shop::Avatar->new;
  my $error  = $avatar->Read('/app/fcgi/templates/default-avatar.png');
  warn "default avatar: $error\n" if $error;
  $error = $avatar->Read($upload->filename) and die "avatar: $error\n";
  my $png = $avatar->thumbnail(32);

  my $s3     = storage();
  my $bucket = $s3->add_bucket({ bucket => 'avatars' })
    // $s3->bucket('avatars');
  $bucket->add_key("customers/$id.png", $png, { content_type => 'image/png' })
    or die 's3: ' . $s3->errstr;
  $self->header_add(-type => 'image/png', -charset => '', -x_customer => $name);
  return $png;
}

# The customers and the templates as ZIP archive, written, read back and
# extracted to check it; last month's archive is missing
sub export {
  my ($self) = @_;
  my $dir    = File::Temp->newdir;
  my $zip    = Archive::Zip->new;
  $zip->addString("id,name\n1,Jane Doe\n2,John Roe\n", 'customers.csv');
  $zip->addTree('/app/fcgi/templates', 'templates') == AZ_OK
    or die "zip: templates\n";
  $zip->writeToFileNamed("$dir/export.zip") == AZ_OK or die "zip: write\n";

  my $check = Archive::Zip->new;
  $check->read("$dir/export.zip") == AZ_OK or die "zip: read\n";
  $check->extractTree('templates', "$dir/checked/") == AZ_OK
    or die "zip: extract\n";
  warn "last month's export missing\n"
    if Archive::Zip->new->read('/srv/exports/last-month.zip') != AZ_OK;

  $self->header_add(-type => 'application/zip', -charset => '');
  open my $fh, '<:raw', "$dir/export.zip" or die "zip: $!\n";
  return do { local $/; <$fh> };
}

sub error_page {
  my ($self, $error) = @_;
  die $error unless blessed $error && $error->isa('My::Shop::Response');
  return $error->apply($self);
}

sub order {
  my ($self) = @_;
  my $id = $self->query->param('id');
  my $order
    = $self->dbh->selectrow_hashref('SELECT id, total FROM orders WHERE id = ?',
      undef, $id)
    or die My::Shop::Response::NotFound->new(what => "order $id");
  return "order $order->{id}: $order->{total}";
}

# The profile's former address
sub history {
  my ($self) = @_;
  die My::Shop::Response::Redirect->new(
    url => '/account/?rm=profile&id=' . $self->query->param('id'));
}

# A support form: the error the customer ran into, with the order attached,
# and their feedback on it with a screenshot
sub feedback {
  my ($self) = @_;
  my $id = $self->query->param('id');
  Sentry::SDK->configure_scope(sub {
    $_[0]->add_attachment({
      bytes        => JSON::PP::encode_json({ order => 0+ $id }),
      filename     => 'order.json',
      content_type => 'application/json'
    });
  });
  eval { die "order $id was charged twice\n" };
  my $event_id    = Sentry::SDK->capture_exception($@);
  my $feedback_id = Sentry::SDK->capture_feedback(
    {
      message             => "I was charged twice for order $id",
      name                => 'Jane Doe',
      contact_email       => 'jane@example.com',
      associated_event_id => $event_id
    },
    {
      attachments => [{
        bytes        => "\x89PNG",
        filename     => 'screen.png',
        content_type => 'image/png'
      }]
    }
  );
  Sentry::SDK->logger->warn('Order %s charged twice',
    [$id], { 'order.id' => 0+ $id });
  Sentry::SDK->metrics->count('support.feedback');
  $self->header_add(-type => 'application/json');
  return JSON::PP::encode_json({
    event => $event_id, feedback => $feedback_id });
}

sub not_found {
  my ($self, $requested) = @_;
  $self->header_add(-status => 404);
  return "unknown run mode: $requested";
}

# As a process does that outgrew its memory limit
sub recycle {
  my ($self) = @_;
  $self->param(exit_after_request => 1);
  return 'bye';
}

1;
