#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Carp qw( croak );
use Path::Tiny qw( path tempdir );
use SimpiCI::Event;
use SimpiCI::Runner;
use SimpiCI::Store;

# A provider that fails fails the preparation, whatever its exit code. Its 78
# is no skip, skip semantics belong to jobs; its 127 is not the 127 of a plan
# without jobs. The executor ends with 1 before any job starts and names the
# provider's own code on standard error.

umask 0077;

# docker as the executor finds it: a provider (the container with the
# /cicd-out mount) ends with TEST_PROVIDER_EXIT, a job writes its basename
# into TEST_TRACE. Everything else, such as the runner's ps, answers nothing.
my $tools = tempdir;
my $docker = $tools->child('bin/docker');
$docker->parent->mkpath;
$docker->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == run ]] || exit 0
provider=no cmd=''
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -v) [[ "${args[i+1]}" == *:/cicd-out ]] && provider=yes ;;
    /cicd/*) cmd="${args[i]}" ;;
  esac
done
[[ "$provider" == no ]] || exit "$TEST_PROVIDER_EXIT"
printf '%s\n' "${cmd##*/}" >>"$TEST_TRACE"
SCRIPT
$docker->chmod(0755);
local $ENV{PATH} = $docker->parent.':'.$ENV{PATH};
local $ENV{SIMPICI_PROVIDERS} = 'example.org/failing-provider';

my $executor = path('bin/simpici-executor')->absolute;

for my $provider_exit (78, 127, 125, 3) {
  subtest 'the executor with a provider that exits '.$provider_exit => sub {
    my $workspace = tempdir;
    # A job of the repository's own: the plan is not empty, nothing but the
    # provider can fail it.
    $workspace->child('.cicd')->mkpath;
    $workspace->child('.cicd/linux+test.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
    $workspace->child('.cicd/linux+test.sh')->chmod(0755);
    my $trace = $workspace->child('trace');
    my $stderr = $workspace->child('stderr');
    local $ENV{CICD_WORKSPACE} = "$workspace";
    local $ENV{RUNNER_TEMP} = "$workspace";
    local $ENV{TEST_TRACE} = "$trace";
    local $ENV{TEST_PROVIDER_EXIT} = $provider_exit;
    system('bash', '-c', 'exec "$0" 2>"$1"', "$executor", "$stderr");
    is $? >> 8, 1, 'ends with 1';
    ok !$trace->exists, 'and starts no job';
    like $stderr->slurp_utf8,
      qr{^SimpiCI: provider example\.org/failing-provider failed with exit \Q$provider_exit\E$}m,
      'naming the provider and its exit code';
  };
}

# The native runner reports what the executor ended with: a failed run, never
# a skipped one.
my $fixture = tempdir;
for my $command (['init', '-q', '-b', 'main'], ['config', 'user.name', 'Test'],
    ['config', 'user.email', 'test@example.invalid']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git fixture failed';
}
$fixture->child('.cicd')->mkpath;
$fixture->child('.cicd/linux+test.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
$fixture->child('.cicd/linux+test.sh')->chmod(0755);
for my $command (['add', '.'], ['commit', '-qm', 'fixture']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git commit failed';
}
my $commit = `git -C $fixture rev-parse HEAD`;
chomp $commit;
my $event = SimpiCI::Event->new(source => 'manual', event => 'push', repository => 'fixture',
  clone_url => "$fixture", ref => 'refs/heads/main', commit => $commit);

for my $provider_exit (78, 127) {
  subtest 'a native run with a provider that exits '.$provider_exit => sub {
    my $root = tempdir;
    local $ENV{RUNNER_TEMP} = "$root";
    local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
    local $ENV{TEST_PROVIDER_EXIT} = $provider_exit;
    my $report = SimpiCI::Runner->new(store => SimpiCI::Store->new(root => $root->child('state')),
      timeout => 30, runner_script => $executor)->run($event);
    is [ $report->@{qw( state exit_code )} ], [ 'failed', 1 ], 'is failed with exit code 1';
    ok !$root->child('trace')->exists, 'and no job ran';
  };
}

done_testing;
