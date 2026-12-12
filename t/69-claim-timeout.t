#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use SimpiCI::Dispatcher;
use SimpiCI::Event;
use SimpiCI::Queue;
use SimpiCI::Store;
use Carp qw( croak );
use JSON::MaybeXS;
use Path::Tiny qw( path tempdir );
use POSIX ();
use Time::HiRes qw( time );

# A claim carries the timeout of the repository entry its grants come from,
# the top-level timeout without one; the lease of a claim outlasts the
# longest of them.

umask 0077;
my $root = tempdir;
my $json = JSON::MaybeXS->new(canonical => 1);

sub repository {
  my ( $name, %override ) = @_;
  return { name => $name, clone_url => '/srv/git/'.$name.'.git', refs => ['refs/heads/main'], %override };
}

my $states = 0;
# A state root with one queued run of the repository of that name.
sub state {
  my ( $name ) = @_;
  my $store = SimpiCI::Store->new(root => $root->child('state-'.++$states));
  SimpiCI::Queue->new(store => $store)->run(SimpiCI::Event->new(source => 'git-poll', event => 'push',
    repository => $name, clone_url => '/srv/git/'.$name.'.git', ref => 'refs/heads/main',
    commit => 'a' x 40));
  return $store;
}

sub claim {
  my ( $name, $config ) = @_;
  my $store = state($name);
  my $dispatcher = SimpiCI::Dispatcher->new(queue => SimpiCI::Queue->new(store => $store), config => $config);
  return ( [ $dispatcher->serve('vm', { operation => 'claim' }) ], $store );
}

my $config = { timeout => 900, repositories => [ repository('owner/lab', timeout => 14400),
  repository('owner/plain'), repository('owner/lab', clone_url => '/srv/git/mirror.git', timeout => 60) ] };

my ( $answer ) = claim('owner/lab', $config);
is $answer->[0]{timeout}, 14400, 'a claim has the timeout of the entry of its repository and clone URL';
( $answer ) = claim('owner/plain', $config);
is $answer->[0]{timeout}, 900, 'and the top-level timeout if the entry has none';
( $answer ) = claim('owner/plain', { repositories => [ repository('owner/plain') ] });
is $answer->[0]{timeout}, 3600, 'and 3600 without either';

my $store;
( $answer, $store ) = claim('owner/plain', { %$config, repositories => [ repository('owner/plain'),
  repository('owner/lab', timeout => 'soon') ] });
is $answer, [ undef, 'configuration unusable',
  'SimpiCI::Dispatcher repository owner/lab (repositories[1]): timeout must be a positive integer' ],
  'an entry timeout that cannot be used fails every claim, as one of a grant does';
is $json->decode($store->root->child('queue/1.json')->slurp_utf8)->{state}, 'queued', 'without taking the lease';

is(SimpiCI::Dispatcher->longest_timeout($config), 14400, 'the longest timeout is that of an entry');
is(SimpiCI::Dispatcher->longest_timeout({ timeout => 900, repositories => [ repository('a', timeout => 60) ] }),
  900, 'or the top-level one');
is(SimpiCI::Dispatcher->longest_timeout({ repositories => [ repository('a', timeout => 'soon') ] }), 3600,
  'of those that can be used, 3600 without any');

# simpici-dispatch leases a claim for the longest timeout and 30 minutes.
{
  my $state = state('owner/plain');
  my $file = $root->child('dispatch.json');
  $file->spew_utf8($json->encode({ %$config, mode => 'dispatcher', root => $state->root->stringify }));
  my $request = $root->child('request');
  $request->spew_utf8($json->encode({ operation => 'claim' }));
  my $before = time;
  my $pid = fork;
  croak 'fork failed' unless defined $pid;
  unless ($pid) {
    open STDIN, '<', "$request" or POSIX::_exit(97);
    open STDOUT, '>', $root->child('response')->stringify or POSIX::_exit(97);
    exec $^X, '-I'.path('lib')->absolute, path('bin/simpici-dispatch')->absolute->stringify,
      '--config', "$file", '--worker', 'vm' or POSIX::_exit(98);
  }
  waitpid($pid, 0);
  is $? >> 8, 0, 'simpici-dispatch serves the claim';
  is $json->decode($root->child('response')->slurp_utf8)->{timeout}, 900, 'with the timeout of the entry';
  my $expires = $json->decode($state->root->child('queue/1.json')->slurp_utf8)->{expires};
  ok $expires >= int($before) + 14400 + 1800 && $expires <= time + 14400 + 1800,
    'and a lease that outlasts the longest timeout of the configuration';
}

done_testing;
