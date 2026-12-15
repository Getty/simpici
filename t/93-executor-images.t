#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Path::Tiny qw( path tempdir );

# The image of a job is the image expression of its file name, resolved to a
# registry reference: an alias, a Docker Hub repository with its tag, or a
# repository behind its own registry host. The plan of SIMPICI_PLAN_ONLY=true
# shows the reference each job runs in.

umask 0077;

# No docker is asked for a plan; should one be, it fails instead of pulling.
my $tools = tempdir;
my $docker = $tools->child('docker');
$docker->spew_utf8("#!/bin/sh\necho 'docker must not run for a plan' >&2\nexit 1\n");
$docker->chmod(0755);
local $ENV{PATH} = $tools.':'.$ENV{PATH};
local $ENV{SIMPICI_PROVIDERS} = '';
local $ENV{SIMPICI_PLAN_ONLY} = 'true';
delete local $ENV{SIMPICI_JOBS_DIR};

my $executor = path('bin/simpici-executor')->absolute;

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

sub run_plan {
  my ( $workspace ) = @_;
  my $stdout = $workspace->child('stdout');
  my $stderr = $workspace->child('stderr');
  local $ENV{CICD_WORKSPACE} = "$workspace";
  local $ENV{RUNNER_TEMP} = "$workspace";
  system('bash', '-c', 'exec "$0" >"$1" 2>"$2"', "$executor", "$stdout", "$stderr");
  return ( $? >> 8, $stdout->slurp_raw, $stderr->slurp_raw );
}

# File name, resolved image, job name; the plan line is rank, phase, image,
# job and file name, separated by tabs.
my @cases = (
  # The aliases: one component, no tag, the official image at :latest.
  [ 'linux+test.sh',  'docker.io/library/debian:latest', 'linux' ],
  [ 'perl+test.sh',   'docker.io/library/perl:latest',   'perl' ],
  [ 'node+test.sh',   'docker.io/library/node:latest',   'node' ],
  [ 'python+test.sh', 'docker.io/library/python:latest', 'python' ],
  # One component with a tag: an official image on Docker Hub.
  [ 'perl+5.40+test.sh',   'docker.io/library/perl:5.40',   'perl+5.40' ],
  [ 'node+22+test.sh',     'docker.io/library/node:22',     'node+22' ],
  [ 'debian+12.7+test.sh', 'docker.io/library/debian:12.7', 'debian+12.7' ],
  # A user's repository on Docker Hub, and a path of more components.
  [ 'application+dingens+13+test.sh', 'docker.io/application/dingens:13', 'application+dingens+13' ],
  [ 'acme+team+builder+1.2-slim+test.sh', 'docker.io/acme/team/builder:1.2-slim', 'acme+team+builder+1.2-slim' ],
  # A first component with a dot is the registry host.
  [ 'ghcr.io+application+dingens+13+test.sh', 'ghcr.io/application/dingens:13', 'ghcr.io+application+dingens+13' ],
  [ 'ghcr.io+acme+builder+3+package.tar.sh', 'ghcr.io/acme/builder:3', 'tar', 'package' ],
  [ 'registry.example.org+acme+team+builder+3+test.sh', 'registry.example.org/acme/team/builder:3', 'registry.example.org+acme+team+builder+3' ],
  [ 'docker.io+library+debian+12+test.sh', 'docker.io/library/debian:12', 'docker.io+library+debian+12' ],
);

my %rank = ( test => 30, package => 40 );

subtest 'every image form resolves to its registry reference' => sub {
  my $workspace = workspace_with(map { $_->[0] } @cases);
  my ( $exit, $stdout, $stderr ) = run_plan($workspace);
  is $exit, 0, 'the plan is shown';
  is $stderr, '', 'without a complaint';
  my %line_of = map { ( split /\t/ )[4] => $_ } split /\n/, $stdout;
  is [ sort keys %line_of ], [ sort map { $_->[0] } @cases ], 'one line per job file';
  for my $case (@cases) {
    my ( $file, $image, $job, $phase ) = @$case;
    $phase //= 'test';
    is $line_of{$file}, join("\t", $rank{$phase}, $phase, $image, $job, $file),
      $file.' runs in '.$image;
  }
};

subtest 'one component without a tag is no alias' => sub {
  my $workspace = workspace_with('linux+test.sh', 'ubuntu+test.sh');
  my ( $exit, $stdout, $stderr ) = run_plan($workspace);
  is $exit, 64, 'ends the plan with 64';
  is $stderr, "SimpiCI: image needs an alias or explicit tag: ubuntu\n", 'and names the image';
  is $stdout, '', 'shows no plan';
};

subtest 'neither a digest nor a registry port is part of a file name' => sub {
  for my $file ('perl@sha256+test.sh', 'localhost:5000+acme+app+1+test.sh') {
    my $workspace = workspace_with($file);
    my ( $exit, $stdout, $stderr ) = run_plan($workspace);
    is $exit, 64, $file.' ends the plan with 64';
    is $stderr, 'SimpiCI: unsafe script name: '.$file."\n", 'and is named';
    is $stdout, '', 'without a plan';
  }
};

done_testing;
