#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Carp qw( croak );
use Path::Tiny qw( path tempdir );
use SimpiCI::Event;
use SimpiCI::Runner;
use SimpiCI::Store;

# The last line a job writes need not end with a newline, and it is often the
# error message. It belongs in the tagged stream like every other line, ended
# there with a newline of its own; the job's log file keeps its output as it
# was, byte for byte.

umask 0077;

# docker as the executor finds it: every job writes two lines, the second
# without a newline, and fails. Everything else, such as the runner's ps,
# answers nothing.
my $tools = tempdir;
my $docker = $tools->child('bin/docker');
$docker->parent->mkpath;
$docker->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
[[ "${1:-}" == run ]] || exit 0
printf 'first line\n'
printf 'last words'
exit 3
SCRIPT
$docker->chmod(0755);
local $ENV{PATH} = $docker->parent.':'.$ENV{PATH};

my $executor = path('bin/simpici-executor')->absolute;

subtest 'the executor' => sub {
  my $workspace = tempdir;
  $workspace->child('.cicd')->mkpath;
  $workspace->child('.cicd/linux+test.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
  $workspace->child('.cicd/linux+test.sh')->chmod(0755);
  my $temp = tempdir;
  my $stdout = $workspace->child('stdout');
  local $ENV{CICD_WORKSPACE} = "$workspace";
  local $ENV{RUNNER_TEMP} = "$temp";
  system('bash', '-c', 'exec "$0" >"$1" 2>/dev/null', "$executor", "$stdout");
  is $? >> 8, 1, 'fails the run';
  my $tagged = $stdout->slurp_raw;
  like $tagged, qr{^\[test/linux\] first line\n}m, 'tags the first line';
  like $tagged, qr{^\[test/linux\] last words\n}m,
    'and the last one without a newline, ending it with one';
  my ( $log ) = $temp->children(qr/\Asimpici\./);
  is $log->child('log.test.linux')->slurp_raw, "first line\nlast words",
    'the log file of the job has its output unchanged';
};

# The native runner's log of the run is the tagged stream.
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

subtest 'a native run' => sub {
  my $root = tempdir;
  local $ENV{RUNNER_TEMP} = "$root";
  my $report = SimpiCI::Runner->new(store => SimpiCI::Store->new(root => $root->child('state')),
    timeout => 30, runner_script => $executor)->run($event);
  is $report->{state}, 'failed', 'is failed';
  like $root->child('state/public/runs/1.log')->slurp_utf8, qr{^\[test/linux\] last words$}m,
    'and its log has the last line of the job';
};

done_testing;
