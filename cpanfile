requires 'HTTP::Status';

# 0.083 verifies TLS certificates by default (CVE-2023-31486)
requires 'HTTP::Tiny', '0.083';
requires 'List::Util',  '1.44';
requires 'Mojolicious', '>= 8';
requires 'Time::HiRes';
requires 'Try::Tiny';
requires 'perl', '5.030';

feature 'cgiapp', 'CGI::Application plugin' => sub {
  requires 'CGI';
  requires 'CGI::Application';
};

suggests 'Cpanel::JSON::XS';
suggests 'IO::Socket::Socks';
suggests 'IO::Socket::SSL';
suggests 'Net::DNS::Native';
suggests 'Role::Tiny';

on 'test' => sub {
  requires 'Capture::Tiny';
  requires 'DBD::SQLite';
  requires 'CGI';
  requires 'CGI::Application';
  requires 'Devel::Cycle';
  requires 'Devel::StackTrace';
  requires 'Exception::Class';
  requires 'Import::Into';
  requires 'PadWalker';
  requires 'LWP::UserAgent';
  requires 'Test::Exception';
  requires 'Test::Spec';
};

# The tools that judge the code (t/critic.t, t/tidy.t, t/imports.t) at exact
# versions: each release may judge differently and fail the build without a
# code change. For developers, tidy-all and CI alike; bump them deliberately,
# together with the reformatting.
on 'develop' => sub {
  requires 'App::perlimports',    '== 0.000067';
  requires 'CPAN::Uploader',      '0';
  # Generates META.json, Build.PL and README.md, and drives the release
  requires 'Minilla',             '== v3.3.2';
  requires 'PPI',                 '== 1.291';
  requires 'Perl::Critic',        '== 1.156';
  requires 'Perl::Tidy',          '== 20260826';
  requires 'Test::CPAN::Meta',    '0';
  requires 'Test::MinimumVersion::Fast', '0.04';
  requires 'Test::Perl::Critic',  '== 1.04';
  requires 'Test::PerlTidy',      '== 20260110';
  requires 'Test::Pod',           '1.14';
  requires 'Test::Pod::Coverage', '1.04';
};
