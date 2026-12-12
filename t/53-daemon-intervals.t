#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use SimpiCI::App::Eventd;
use SimpiCI::Dispatcher;
use SimpiCI::Store;
use Carp qw( croak );
use Fcntl qw( LOCK_EX );
use JSON::MaybeXS;
use Path::Tiny qw( path tempdir );

# Each repository entry is polled after its own interval, the global one if
# it has none; the daemon waits in one place until the earliest entry is
# due, and at the latest for the global interval. A local entry gets a
# runner with its own timeout and settings, and an environment a dead runner
# left up is taken down when the daemon starts.

umask 0077;
my $root = tempdir;
my $json = JSON::MaybeXS->new(canonical => 1);

# A clock the test moves: reading the refs of a repository takes a second,
# and waiting takes until the deadline, or as far as a test says.
our ( $clock, @polled, @waited, @runners, @expired, $short_wait );

{
  package Test::Poller;
  sub new { my ( $class, %argument ) = @_; return bless {%argument}, $class }
  sub observe {
    my ( $self ) = @_;
    push @main::polled, $main::clock.' '.$self->{repository}{name};
    $main::clock += 1;
    return {};
  }
  sub rejection { return }
  sub poll { return [] }

  package Test::Runner;
  sub new { my ( $class, %argument ) = @_; push @main::runners, {%argument}; return bless {%argument}, $class }
  sub has_environment { 0 }

  package Test::Dispatcher;
  our @ISA = ('SimpiCI::Dispatcher');
  sub new { my ( $class ) = @_; return bless {}, $class }
  sub expire_leases { push @main::expired, $main::clock; return () }

  package Test::Daemon;
  our @ISA = ('SimpiCI::App::Eventd');
  sub poller_class { 'Test::Poller' }
  sub runner_class { 'Test::Runner' }
  sub dispatcher_class { 'Test::Dispatcher' }
  sub wait_until {
    my ( $class, $deadline ) = @_;
    push @main::waited, $deadline;
    die "enough cycles\n" if @main::waited >= 6;
    $main::clock = $main::short_wait ? ( $main::clock + $deadline ) / 2 : $deadline;
    $main::short_wait = 0;
    return;
  }
}

sub configure {
  my ( $name, %config ) = @_;
  my $file = $root->child($name.'.json');
  $file->spew_utf8($json->encode({ root => $root->child($name)->stringify, %config }));
  return $file;
}

sub repository {
  my ( $name, %override ) = @_;
  return { name => $name, clone_url => '/srv/git/'.$name.'.git', refs => ['refs/heads/main'], %override };
}

sub cycles {
  my ( $config ) = @_;
  local ( $clock, @polled, @waited, @runners, @expired ) = ( 1000 );
  no warnings 'redefine';
  local *SimpiCI::App::Eventd::time = sub { $clock };
  my $died = dies { Test::Daemon->run('--config', "$config") };
  return ( $died, [ @polled ], [ @waited ], [ @runners ], [ @expired ] );
}

subtest 'entries without an interval of their own' => sub {
  my ( $died, $polled, $waited ) = cycles(configure('plain', interval => 60,
    repositories => [ repository('a'), repository('b') ]));
  is $died, "enough cycles\n", 'the daemon polls until the test ends it';
  is $polled, [ '1000 a', '1001 b', '1062 a', '1063 b', '1124 a', '1125 b', '1186 a', '1187 b',
    '1248 a', '1249 b', '1310 a', '1311 b' ], 'every cycle polls every entry';
  is $waited, [ 1062, 1124, 1186, 1248, 1310, 1372 ],
    'and waits the global interval after the end of the cycle, as before';
};

subtest 'entries with an interval of their own' => sub {
  my ( $died, $polled, $waited ) = cycles(configure('own', interval => 60,
    repositories => [ repository('a'), repository('b', interval => 20), repository('c', interval => 150) ]));
  is $polled, [ '1000 a', '1001 b', '1002 c', '1023 b', '1044 b', '1063 a', '1065 b', '1086 b' ],
    'each entry is polled when its interval after the end of its cycle is over';
  is $waited, [ 1023, 1044, 1063, 1065, 1086, 1107 ], 'and the daemon waits until the earliest is due';
};

subtest 'a wait that ends early' => sub {
  local $short_wait = 1;
  my ( $died, $polled, $waited ) = cycles(configure('early', interval => 60,
    repositories => [ repository('a') ]));
  is $polled, [ '1000 a', '1061 a', '1122 a', '1183 a', '1244 a' ], 'polls no entry before it is due';
  is $waited, [ 1061, 1061, 1122, 1183, 1244, 1305 ], 'but waits again for it';
};

subtest 'dispatcher mode' => sub {
  my ( $died, $polled, $waited, undef, $expired ) = cycles(configure('dispatching', mode => 'dispatcher',
    interval => 60, repositories => [ repository('a', interval => 300) ]));
  is $polled, [ '1000 a', '1301 a' ], 'an entry is polled after its interval';
  is $expired, [ 1000, 1061, 1121, 1181, 1241, 1301 ],
    'and the leases are ended at least once in the global interval';
  is $waited, [ 1061, 1121, 1181, 1241, 1301, 1362 ], 'for which the daemon wakes';
};

subtest 'the runner of an entry' => sub {
  my $environment = { name => 'lab', up => ['/bin/true'], down => ['/bin/true'], phases => ['test'] };
  my ( undef, undef, undef, $runners ) = cycles(configure('runners', timeout => 900, runner => '/bin/true',
    repositories => [ repository('a'), repository('b', timeout => 14400, jobs_dir => '.cicd-lab',
      docker_phases => ['test'], secret_phases => [], environment => $environment) ]));
  is [ map { $_->{timeout} } @$runners ], [ 900, 14400 ], 'has the timeout of the entry, the global one without';
  ok !( grep { exists $runners->[0]{$_} } qw( jobs_dir docker_phases secret_phases environment ) ),
    'is told nothing of the settings an entry does not have';
  is [ $runners->[1]->@{qw( jobs_dir docker_phases secret_phases environment )} ],
    [ '.cicd-lab', ['test'], [], { %$environment, down_timeout => 900 } ],
    'and the settings of one that has them, down_timeout 900 by default';
};

#### An environment a dead runner left up

{
  my $fixture = $root->child('fixture');
  system('git', 'init', '-q', '-b', 'main', "$fixture") == 0 or croak 'git init failed';
  system('git', '-C', "$fixture", '-c', 'user.name=SimpiCI Test', '-c', 'user.email=test@example.invalid',
    'commit', '-q', '--allow-empty', '-m', 'fixture') == 0 or croak 'git commit failed';
  my $tools = tempdir;
  my $down = $tools->child('down');
  $down->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
printf 'down %s %s\n' "$CICD_RUN_NUMBER" "$CICD_REPOSITORY" >> "$TEST_TRACE"
exit "${TEST_DOWN_EXIT:-0}"
SCRIPT
  my $up = $tools->child('up');
  $up->spew_utf8("#!/bin/sh\necho up >> \"\$TEST_TRACE\"\n");
  $_->chmod(0755) for $up, $down;
  my $state = $root->child('stale');
  my $environment = { name => 'lab', up => [ "$up" ], down => [ "$down" ], phases => ['test'] };
  my $config = configure('stale', repositories => [
    repository('owner/lab', clone_url => "$fixture", build_initial => JSON->false, environment => $environment),
    repository('owner/other', clone_url => "$fixture", refs => ['refs/heads/other'], environment => $environment),
  ]);
  my $trace = $root->child('trace');
  local $ENV{TEST_TRACE} = "$trace";
  my $store = SimpiCI::Store->new(root => $state);
  my $mark = sub {
    $store->write_json('environments/lab.json', { run => 7, repository => 'owner/lab',
      ref => 'refs/heads/main', commit => 'a' x 40 });
    $store->prepare;
  };

  $mark->();
  my ( $status, $warnings );
  my $died = dies { $warnings = warnings { $status = SimpiCI::App::Eventd->run('--config', "$config", '--once',
    '--runner', '/bin/true') } };
  is [ $died, $status, $warnings ], [ undef, 0, [] ], 'simpicid starts and polls';
  is [ $trace->lines_utf8({ chomp => 1 }) ], [ 'down 7 owner/lab' ],
    'after it took the environment down once, for the run that left it up';
  ok !$state->child('environments/lab.json')->exists, 'and removed the marker';
  $trace->remove;

  $mark->();
  {
    local $ENV{TEST_DOWN_EXIT} = 3;
    $died = dies { $warnings = warnings { $status = SimpiCI::App::Eventd->run('--config', "$config", '--once',
      '--runner', '/bin/true') } };
  }
  is [ $died, $status ], [ undef, 0 ], 'a down that fails does not keep the daemon from polling';
  is $warnings, [ "SimpiCI::Runner environment lab down exited with 3; it stays marked as up\n" ],
    'it is warned';
  ok $state->child('environments/lab.json')->exists, 'and the marker stays';
  $trace->remove;

  my $lock = $state->child('environments/lab.lock')->opena_raw;
  flock($lock, LOCK_EX) or croak 'cannot lock';
  $died = dies { $status = SimpiCI::App::Eventd->run('--config', "$config", '--once', '--runner', '/bin/true') };
  is [ $died, $status ], [ undef, 0 ], 'with the environment in use by another process';
  ok !$trace->exists, 'nothing is taken down';
  close $lock;
}

done_testing;
