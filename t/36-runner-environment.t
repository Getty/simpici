#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Carp qw( croak );
use Fcntl qw( LOCK_EX LOCK_NB );
use JSON::MaybeXS;
use Path::Tiny qw( path tempdir );
use POSIX qw( WNOHANG );
use Time::HiRes qw( sleep time );
use SimpiCI::Event;
use SimpiCI::Runner;
use SimpiCI::Store;

# A runner with an environment brings it up on the host before the executor
# and takes it down after it, whatever ended the run: one run at a time per
# environment, and an environment a dead runner left up is taken down before
# the next up.

my $fixture = tempdir;
for my $command (['init', '-q', '-b', 'main'], ['config', 'user.name', 'Test'],
    ['config', 'user.email', 'test@example.invalid']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git fixture failed';
}
$fixture->child('tracked')->spew_utf8('exact revision');
for my $command (['add', '.'], ['commit', '-qm', 'fixture']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git commit failed';
}
my $commit = `git -C $fixture rev-parse HEAD`;
chomp $commit;
my $event = SimpiCI::Event->new(source => 'manual', event => 'push', repository => 'owner/lab',
  clone_url => "$fixture", ref => 'refs/heads/main', commit => $commit);

# up, down and the executor write down what they were started with. up
# hands a file over, and the executor reads it.
my $tools = tempdir;
my $up = $tools->child('up');
$up->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
printf 'up %s %s %s %s %s\n' "$CICD_RUN_NUMBER" "$CICD_REPOSITORY" "$CICD_REF" "$CICD_COMMIT" \
  "$(pwd -P)" >> "$TEST_TRACE"
printf 'up writes to the log\n'
printf 'LAB_HOST=lab.example\n' > "$SIMPICI_ENVIRONMENT_DIR/env"
if [[ -n "${TEST_UP_SLEEP:-}" ]]; then
  printf '%s\n' "$$" > "$TEST_STARTED"
  sleep "$TEST_UP_SLEEP"
fi
exit "${TEST_UP_EXIT:-0}"
SCRIPT
my $down = $tools->child('down');
$down->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
handover=without-handover
[[ -f env ]] && handover=with-handover
printf 'down %s %s %s %s %s %s\n' "$CICD_RUN_NUMBER" "$CICD_REPOSITORY" "$CICD_REF" "$CICD_COMMIT" \
  "$(pwd -P)" "$handover" >> "$TEST_TRACE"
printf 'down writes to the log\n'
exit "${TEST_DOWN_EXIT:-0}"
SCRIPT
my $executor = $tools->child('executor');
$executor->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
printf 'executor %s %s %s %s %s\n' "${SIMPICI_JOBS_DIR:-}" "${SIMPICI_DOCKER_PHASES:-}" \
  "$SIMPICI_ENVIRONMENT_PHASES" "$(cat "$SIMPICI_ENVIRONMENT_DIR/env")" "${CICD_ROOT##*/}" >> "$TEST_TRACE"
if [[ -n "${TEST_EXECUTOR_SLEEP:-}" ]]; then
  printf '%s\n' "$$" > "$TEST_STARTED"
  sleep "$TEST_EXECUTOR_SLEEP"
fi
exit "${TEST_EXECUTOR_EXIT:-0}"
SCRIPT
# A run whose executor did not end with 0 asks docker for its containers.
# There are none.
my $docker = $tools->child('bin/docker');
$docker->parent->mkpath;
$docker->spew_utf8("#!/bin/sh\nexit 0\n");
$_->chmod(0755) for $up, $down, $executor, $docker;
local $ENV{PATH} = $docker->parent.':'.$ENV{PATH};
my $json = JSON::MaybeXS->new;

sub runner {
  my ( $root, %override ) = @_;
  return SimpiCI::Runner->new(store => SimpiCI::Store->new(root => $root), timeout => 30,
    runner_script => $executor, jobs_dir => '.cicd-lab', docker_phases => ['test'],
    environment => { name => 'lab', up => [ "$up" ], down => [ "$down", 'extra argument' ],
      phases => [qw( test deploy )], down_timeout => 30 }, %override);
}

# A run in this process, with these variables for the scripts.
sub run_with {
  my ( $root, %environment ) = @_;
  my $trace = $root->child('trace');
  local @ENV{ keys %environment } = values %environment;
  local $ENV{TEST_TRACE} = "$trace";
  local $ENV{TEST_STARTED} = $root->child('started')->stringify;
  my $warnings = [];
  my $report;
  $warnings = warnings { $report = runner($root->child('state'))->run($event) };
  return ( $report, trace($root), $warnings );
}

sub trace {
  my ( $root ) = @_;
  my $trace = $root->child('trace');
  return [] unless $trace->is_file;
  my $lines = [ $trace->lines_utf8({ chomp => 1 }) ];
  $trace->remove;
  return $lines;
}

sub handover { $_[0]->child('state/environments/lab')->realpath }

sub up_line { 'up '.$_[0].' owner/lab refs/heads/main '.$commit.' '.handover($_[1]) }

sub down_line { 'down '.$_[0].' owner/lab refs/heads/main '.$commit.' '.handover($_[1]).' '.$_[2] }

my $executor_line = 'executor .cicd-lab test test deploy LAB_HOST=lab.example .cicd-lab';

sub published {
  my ( $root, $run ) = @_;
  return $json->decode($root->child('state/public/runs/'.$run.'.json')->slurp_utf8);
}

sub log_of { $_[0]->child('state/public/runs/'.$_[1].'.log')->slurp_utf8 }

subtest 'a run that succeeds' => sub {
  my $root = tempdir;
  $root->child('state/environments/lab')->mkpath;
  my ( $report, $trace, $warnings ) = run_with($root);
  is [ $report->@{qw( state exit_code )} ], [ 'success', 0 ], 'is a success';
  is $trace, [ up_line(1, $root), $executor_line, down_line(1, $root, 'with-handover') ],
    'up, then the executor with the handover and the settings of the repository, then down';
  is $warnings, [], 'without a warning';
  my $log = log_of($root, 1);
  like $log, qr/^up writes to the log$/m, 'what up prints is in the log of the run';
  like $log, qr/^down writes to the log$/m, 'and what down prints';
  ok !$root->child('state/environments/lab')->exists, 'the handover directory is removed after down';
  ok !$root->child('state/environments/lab.json')->exists, 'and the marker';
  ok $root->child('state/environments/lab.lock')->is_file, 'the lock stays';
  ok !( grep { /\Q$fixture\E|work\/1/ } @$trace ), 'up and down never run in the checkout';
};

subtest 'the handover directory' => sub {
  my $root = tempdir;
  my ( $report, $trace ) = run_with($root, TEST_DOWN_EXIT => 1);
  my $directory = $root->child('state/environments/lab');
  is( ( stat $directory->stringify )[2] & 07777, 0700, 'is private to the account' );
  unlike "$directory", qr{/public/}, 'and outside the published tree';
};

subtest 'a job that fails' => sub {
  my $root = tempdir;
  my ( $report, $trace ) = run_with($root, TEST_EXECUTOR_EXIT => 1);
  is [ $report->@{qw( state exit_code )} ], [ 'failed', 1 ], 'fails the run';
  is $trace, [ up_line(1, $root), $executor_line, down_line(1, $root, 'with-handover') ],
    'and down runs after it';
};

subtest 'a run that is not over within its limit' => sub {
  my $root = tempdir;
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  local $ENV{TEST_STARTED} = $root->child('started')->stringify;
  local $ENV{TEST_EXECUTOR_SLEEP} = 60;
  my $report = runner($root->child('state'), timeout => 2)->run($event);
  is [ $report->@{qw( state exit_code )} ], [ 'timed_out', 124 ], 'is timed out';
  is trace($root), [ up_line(1, $root), $executor_line, down_line(1, $root, 'with-handover') ],
    'and down runs after the executor was ended';
};

subtest 'up and the executor share the limit' => sub {
  my $root = tempdir;
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  local $ENV{TEST_STARTED} = $root->child('started')->stringify;
  local $ENV{TEST_UP_SLEEP} = 3;
  local $ENV{TEST_EXECUTOR_SLEEP} = 60;
  my $started = time;
  my $report = runner($root->child('state'), timeout => 5)->run($event);
  my $took = time - $started;
  is $report->{state}, 'timed_out', 'the run is timed out';
  ok $took < 7.5, 'within the limit after up began, not up and a whole limit after it ('
    .sprintf('%.1f', $took).' s)';
};

subtest 'an up that is not over within the limit' => sub {
  my $root = tempdir;
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  local $ENV{TEST_STARTED} = $root->child('started')->stringify;
  local $ENV{TEST_UP_SLEEP} = 60;
  my $report = runner($root->child('state'), timeout => 2)->run($event);
  is [ $report->@{qw( state exit_code )} ], [ 'timed_out', 124 ], 'times the run out';
  is trace($root), [ up_line(1, $root), down_line(1, $root, 'with-handover') ],
    'starts no executor, and down runs';
  like log_of($root, 1), qr/^SimpiCI::Runner environment lab up was not over within 2 s$/m,
    'the log says so';
};

subtest 'an up that fails' => sub {
  for my $exit (3, 78) {
    my $root = tempdir;
    my ( $report, $trace ) = run_with($root, TEST_UP_EXIT => $exit);
    is [ $report->@{qw( state exit_code )} ], [ 'failed', $exit ],
      'fails the run with the exit code of up, '.$exit;
    is $trace, [ up_line(1, $root), down_line(1, $root, 'with-handover') ],
      'starts no executor, and down runs';
    like log_of($root, 1), qr/^SimpiCI::Runner environment lab up exited with $exit$/m,
      'the log says so';
  }
};

# The runner in a process of its own, told to end with TERM once the step
# that writes TEST_STARTED runs.
sub stopped_run {
  my ( $root, %environment ) = @_;
  local @ENV{ keys %environment } = values %environment;
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  my $started = $root->child('started');
  local $ENV{TEST_STARTED} = "$started";
  my $pid = fork;
  croak 'fork failed' unless defined $pid;
  unless ($pid) {
    open STDERR, '>', $root->child('stderr')->stringify or POSIX::_exit(97);
    eval { runner($root->child('state'))->run($event) };
    POSIX::_exit(0);
  }
  my $deadline = time + 30;
  sleep 0.05 until -s $started || time > $deadline;
  kill 'TERM', $pid;
  my $ended;
  sleep 0.05 until ( $ended = waitpid($pid, WNOHANG) ) != 0 || time > $deadline;
  my $status = $?;
  kill 'KILL', $pid unless $ended;
  return ( $ended == $pid ? $status & 127 : 'still running' );
}

subtest 'a supervisor that is told to end during the jobs' => sub {
  my $root = tempdir;
  my $signal = stopped_run($root, TEST_EXECUTOR_SLEEP => 60);
  is $signal, 15, 'ends by the signal it was sent';
  is trace($root), [ up_line(1, $root), $executor_line, down_line(1, $root, 'with-handover') ],
    'after down ran';
  is [ published($root, 1)->@{qw( state signal exit_code )} ], [ 'signalled', 15, 143 ],
    'the run is signalled';
  ok !$root->child('state/environments/lab.json')->exists, 'the environment is no longer marked';
};

subtest 'a supervisor that is told to end during up' => sub {
  my $root = tempdir;
  my $signal = stopped_run($root, TEST_UP_SLEEP => 60);
  is $signal, 15, 'ends by the signal it was sent';
  is trace($root), [ up_line(1, $root), down_line(1, $root, 'with-handover') ],
    'without an executor, after down ran';
  is published($root, 1)->{state}, 'signalled', 'the run is signalled';
};

# A marker as a runner leaves it that died with the environment up.
sub stale_marker {
  my ( $root, $run ) = @_;
  my $store = SimpiCI::Store->new(root => $root->child('state'));
  $store->write_json('environments/lab.json', { run => $run, repository => 'owner/lab',
    ref => 'refs/heads/main', commit => $commit, started_at => '2026-12-12T00:00:00Z' });
  $root->child('state/environments/lab')->mkpath;
  $root->child('state/environments/lab/env')->spew_utf8("LAB_HOST=old.example\n");
}

subtest 'an environment a dead runner left up' => sub {
  my $root = tempdir;
  stale_marker($root, 41);
  my ( $report, $trace ) = run_with($root);
  is $report->{state}, 'success', 'does not keep the next run from succeeding';
  is $trace, [ down_line(41, $root, 'with-handover'), up_line(1, $root), $executor_line,
    down_line(1, $root, 'with-handover') ],
    'which first takes it down, for the run that brought it up, and then brings it up afresh';
  like log_of($root, 1), qr/^SimpiCI::Runner environment lab was left up by run 41 and is taken down$/m,
    'the log says so';
};

subtest 'an environment that cannot be taken down' => sub {
  my $root = tempdir;
  stale_marker($root, 41);
  my ( $report, $trace, $warnings ) = run_with($root, TEST_DOWN_EXIT => 5);
  is [ $report->@{qw( state exit_code )} ], [ 'failed', 5 ], 'fails the run with the exit code of down';
  is $trace, [ down_line(41, $root, 'with-handover') ], 'without up and without the executor';
  ok $root->child('state/environments/lab.json')->is_file, 'the marker stays';
  is $warnings, [ "SimpiCI::Runner environment lab down exited with 5; it stays marked as up\n" ],
    'and a warning says so';
  like log_of($root, 1), qr/^SimpiCI::Runner environment lab down exited with 5; it stays marked as up$/m,
    'as does the log';
};

subtest 'a down that fails after the jobs' => sub {
  my $root = tempdir;
  my ( $report, $trace, $warnings ) = run_with($root, TEST_DOWN_EXIT => 2);
  is [ $report->@{qw( state exit_code )} ], [ 'success', 0 ], 'leaves the result of the jobs';
  ok $root->child('state/environments/lab.json')->is_file, 'keeps the marker';
  is $warnings, [ "SimpiCI::Runner environment lab down exited with 2; it stays marked as up\n" ],
    'and is warned';
  ( $report, $trace ) = run_with($root);
  is $trace, [ down_line(1, $root, 'with-handover'), up_line(2, $root), $executor_line,
    down_line(2, $root, 'with-handover') ], 'the next run takes it down first';
};

subtest 'an environment in use' => sub {
  my $root = tempdir;
  my $lock_file = $root->child('state/environments/lab.lock');
  $lock_file->parent->mkpath;
  my $lock = $lock_file->opena_raw;
  flock($lock, LOCK_EX | LOCK_NB) or croak 'cannot lock';
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  local $ENV{TEST_STARTED} = $root->child('started')->stringify;
  my $pid = fork;
  croak 'fork failed' unless defined $pid;
  unless ($pid) {
    close $lock;
    eval { runner($root->child('state'))->run($event) };
    POSIX::_exit(0);
  }
  my $log = $root->child('state/public/runs/1.log');
  my $deadline = time + 30;
  sleep 0.05 until ( $log->is_file && $log->slurp_utf8 =~ /waiting/ ) || time > $deadline;
  sleep 0.5;
  is trace($root), [], 'keeps the next run from bringing it up';
  like $log->slurp_utf8, qr/^SimpiCI::Runner environment lab is in use by another run; waiting for it$/m,
    'which says so in its log';
  close $lock;
  my $ended;
  sleep 0.05 until ( $ended = waitpid($pid, WNOHANG) ) != 0 || time > $deadline;
  kill 'KILL', $pid unless $ended;
  is trace($root), [ up_line(1, $root), $executor_line, down_line(1, $root, 'with-handover') ],
    'until it is free';

  flock($lock = $lock_file->opena_raw, LOCK_EX | LOCK_NB) or croak 'cannot lock';
  $pid = fork;
  croak 'fork failed' unless defined $pid;
  unless ($pid) {
    close $lock;
    open STDERR, '>', '/dev/null' or POSIX::_exit(97);
    eval { runner($root->child('state'))->run($event) };
    POSIX::_exit(0);
  }
  $log = $root->child('state/public/runs/2.log');
  sleep 0.05 until ( $log->is_file && $log->slurp_utf8 =~ /waiting/ ) || time > $deadline;
  kill 'TERM', $pid;
  sleep 0.05 until ( $ended = waitpid($pid, WNOHANG) ) != 0 || time > $deadline;
  my $status = $?;
  kill 'KILL', $pid unless $ended;
  is $status & 127, 15, 'a run that is told to end while it waits ends';
  is trace($root), [], 'without up and without down';
  is published($root, 2)->{state}, 'signalled', 'and is signalled';
  close $lock;
};

subtest 'take_down_stale_environment' => sub {
  my $root = tempdir;
  my $runner = runner($root->child('state'));
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  is $runner->take_down_stale_environment, undef, 'without a marker does nothing';
  is trace($root), [], 'and runs no down';

  stale_marker($root, 41);
  $root->child('state/public/runs')->mkpath;
  my $lock = $root->child('state/environments/lab.lock')->opena_raw;
  flock($lock, LOCK_EX | LOCK_NB) or croak 'cannot lock';
  is $runner->take_down_stale_environment, undef, 'with the lock held elsewhere does nothing';
  is trace($root), [], 'the run that holds it is not over';
  close $lock;

  is $runner->take_down_stale_environment, undef, 'takes down what a dead runner left up';
  is trace($root), [ down_line(41, $root, 'with-handover') ], 'for the run that brought it up';
  ok !$root->child('state/environments/lab.json')->exists, 'and removes the marker';
  like log_of($root, 41), qr/^down writes to the log$/m, 'down writes to the log of that run';

  stale_marker($root, 41);
  local $ENV{TEST_DOWN_EXIT} = 4;
  my $result;
  my $warnings = warnings { $result = $runner->take_down_stale_environment };
  is $result->{exit_code}, 4, 'a down that fails is returned';
  is scalar @$warnings, 1, 'and warned';
  ok $root->child('state/environments/lab.json')->is_file, 'and the marker stays';
};

subtest 'settings that cannot be used' => sub {
  my $root = tempdir;
  like dies { runner($root, jobs_dir => '../elsewhere') }, qr/\ASimpiCI::Runner invalid jobs_dir/,
    'a job directory that is a path is refused';
  like dies { runner($root, environment => { name => '../lab', up => [ "$up" ], down => [ "$down" ],
    phases => ['test'], down_timeout => 30 }) }, qr/\ASimpiCI::Runner environment name must be/,
    'an environment name that is a path is refused';
};

done_testing;
