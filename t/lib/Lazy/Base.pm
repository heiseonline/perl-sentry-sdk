package Lazy::Base;
use strict;

# Loaded while Lazy::Derived compiles, like Net::Server for
# Net::Server::PreForkSimple
sub base_method {
  return 'base';
}
1;
