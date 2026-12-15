#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Path::Tiny qw( path tempdir );

# The job file grammar is the ASCII grammar its character classes are written
# as, and the plan is in byte order. Neither follows the locale of the host:
# the same commit is planned and started alike under C and under a UTF-8
# locale whose collation puts "ä" between "a" and "z" and sorts without
# regard to case and punctuation.

umask 0077;

# docker as the executor finds it: a job writes its basename into
# TEST_TRACE. Everything else answers nothing.
my $tools = tempdir;
my $docker = $tools->child('bin/docker');
$docker->parent->mkpath;
$docker->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == run ]] || exit 0
for arg in "$@"; do
  [[ "$arg" == /cicd/* ]] && printf '%s\n' "${arg##*/}" >>"$TEST_TRACE"
done
exit 0
SCRIPT
$docker->chmod(0755);
local $ENV{PATH} = $docker->parent.':'.$ENV{PATH};
local $ENV{SIMPICI_PROVIDERS} = '';
local $ENV{SIMPICI_CONCURRENCY} = 1;
delete local $ENV{SIMPICI_JOBS_DIR};
delete local $ENV{SIMPICI_PLAN_ONLY};

my $executor = path('bin/simpici-executor')->absolute;

# A UTF-8 locale other than C.UTF-8, whose collation follows the code points.
my ( $utf8 ) = grep { /\A(?!C\.)[A-Za-z]+_[A-Z]+\.utf-?8\z/i } split /\n/, `locale -a 2>/dev/null`;

# Byte strings: the file names are what the file system has.
my $umlaut = "\xc3\xa4";
# Byte order: B a a-c a_b ab. A UTF-8 collation puts them as a a_b ab a-c B.
my @jobs = qw( B a a-c a_b ab );

sub workspace_with {
  my ( @names ) = @_;
  my $workspace = tempdir;
  $workspace->child('.cicd')->mkpath;
  for my $name (@names) {
    my $file = $workspace->child('.cicd/'.$name);
    $file->spew_raw("#!/bin/sh\nexit 0\n");
    $file->chmod(0755);
  }
  return $workspace;
}

sub run_executor {
  my ( $locale, $workspace, %env ) = @_;
  my $stdout = $workspace->child('stdout');
  my $stderr = $workspace->child('stderr');
  local $ENV{LC_ALL} = $locale;
  local $ENV{CICD_WORKSPACE} = "$workspace";
  local $ENV{RUNNER_TEMP} = "$workspace";
  local $ENV{TEST_TRACE} = $workspace->child('trace')->stringify;
  local @ENV{keys %env} = values %env;
  system('bash', '-c', 'exec "$0" >"$1" 2>"$2"', "$executor", "$stdout", "$stderr");
  return ( $? >> 8, $stdout->slurp_raw, $stderr->slurp_raw );
}

sub check_locale {
  my ( $locale ) = @_;

  subtest 'a job name with a letter beyond ASCII' => sub {
    my $workspace = workspace_with('linux+test.sh', 'linux+test.'.$umlaut.'.sh');
    my ( $exit, $stdout, $stderr ) = run_executor($locale, $workspace, SIMPICI_PLAN_ONLY => 'true');
    is $exit, 64, 'ends the plan with 64';
    like $stderr, qr/\ASimpiCI: unsafe script name: linux\+test\.\Q$umlaut\E\.sh$/m,
      'and names the file';
    is $stdout, '', 'shows no plan';
  };

  subtest 'a job directory with a letter beyond ASCII' => sub {
    my $workspace = workspace_with();
    $workspace->child('jobs'.$umlaut)->mkpath;
    my ( $exit, undef, $stderr ) = run_executor($locale, $workspace,
      SIMPICI_PLAN_ONLY => 'true', SIMPICI_JOBS_DIR => 'jobs'.$umlaut);
    is $exit, 64, 'ends the executor with 64';
    like $stderr, qr/\ASimpiCI: invalid SIMPICI_JOBS_DIR/, 'and names the setting';
  };

  my @names = ( 'linux+build.z.sh', map { 'linux+test.'.$_.'.sh' } @jobs );

  subtest 'the plan' => sub {
    my $workspace = workspace_with(reverse @names);
    my ( $exit, $stdout ) = run_executor($locale, $workspace, SIMPICI_PLAN_ONLY => 'true');
    is $exit, 0, 'is shown';
    my @lines = split /\n/, $stdout;
    is [ map { ( split /\t/ )[3] } @lines ], [ 'z', @jobs ],
      'phase by phase, in byte order of the job names';
    is \@lines, [ sort @lines ], 'and in byte order as a whole';
  };

  subtest 'the start order' => sub {
    my $workspace = workspace_with(reverse @names);
    my ( $exit ) = run_executor($locale, $workspace);
    is $exit, 0, 'the run succeeds';
    is [ $workspace->child('trace')->lines_raw({ chomp => 1 }) ], \@names,
      'its jobs start in the order of the plan';
  };
}

subtest 'under C' => sub { check_locale('C') };

subtest 'under a UTF-8 locale' => sub {
  skip_all 'no UTF-8 locale other than C.UTF-8 is installed (locale -a)' unless $utf8;
  note 'locale '.$utf8;
  check_locale($utf8);
};

done_testing;
