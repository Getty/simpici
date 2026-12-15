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

# The resolved reference is checked when the plan is made, not by docker
# when the job starts: a plan that shows it would otherwise run the earlier
# phases and fail only then. File name, the line on standard error.
my @refused = (
  [ 'a++b+test.sh',           'SimpiCI: empty image component in a++b+test.sh' ],
  [ 'acme+app++test.sh',      'SimpiCI: empty image component in acme+app++test.sh' ],
  [ 'ghcr.io+13+test.sh',     'SimpiCI: invalid image reference ghcr.io:13 in ghcr.io+13+test.sh' ],
  [ 'localhost+1+test.sh',    'SimpiCI: invalid image reference localhost:1 in localhost+1+test.sh' ],
  [ 'Acme+app+1+test.sh',     'SimpiCI: invalid image reference docker.io/Acme/app:1 in Acme+app+1+test.sh' ],
  [ 'ghcr.io+acme+App+1+test.sh', 'SimpiCI: invalid image reference ghcr.io/acme/App:1 in ghcr.io+acme+App+1+test.sh' ],
  [ 'Perl+5.40+test.sh',      'SimpiCI: invalid image reference docker.io/library/Perl:5.40 in Perl+5.40+test.sh' ],
  [ '_acme+app+1+test.sh',    'SimpiCI: invalid image reference docker.io/_acme/app:1 in _acme+app+1+test.sh' ],
  [ 'acme+app_-x+1+test.sh',  'SimpiCI: invalid image reference docker.io/acme/app_-x:1 in acme+app_-x+1+test.sh' ],
  [ 'acme+app___x+1+test.sh', 'SimpiCI: invalid image reference docker.io/acme/app___x:1 in acme+app___x+1+test.sh' ],
  [ 'acme+app-+1+test.sh',    'SimpiCI: invalid image reference docker.io/acme/app-:1 in acme+app-+1+test.sh' ],
  [ 'perl+.5+test.sh',        'SimpiCI: invalid image reference docker.io/library/perl:.5 in perl+.5+test.sh' ],
  [ 'perl+-5+test.sh',        'SimpiCI: invalid image reference docker.io/library/perl:-5 in perl+-5+test.sh' ],
  [ 'perl+'.('a' x 129).'+test.sh',
    'SimpiCI: invalid image reference docker.io/library/perl:'.('a' x 129).' in perl+'.('a' x 129).'+test.sh' ],
  # The name ahead of the tag is 255 characters at most.
  [ ('a' x 238).'+1+test.sh',
    'SimpiCI: invalid image reference docker.io/library/'.('a' x 238).':1 in '.('a' x 238).'+1+test.sh' ],
);

sub assert_refused {
  my ( $workspace, $file, $line ) = @_;
  my ( $exit, $stdout, $stderr ) = run_plan($workspace);
  is $exit, 64, $file.' ends the plan with 64';
  is $stderr, $line."\n", 'and is named';
  is $stdout, '', 'without a plan';
  # Not only the plan: a run is refused as well, before any job starts.
  local $ENV{SIMPICI_PLAN_ONLY} = 'false';
  ( $exit, $stdout, $stderr ) = run_plan($workspace);
  is $exit, 64, $file.' ends a run with 64';
  is $stderr, $line."\n", 'before docker is asked to start a job';
}

subtest 'an image that is no valid reference is refused at planning' => sub {
  for my $case (@refused) {
    my ( $file, $line ) = @$case;
    assert_refused(workspace_with('linux+prepare.sh', $file), $file, $line);
  }
};

subtest 'the separators and tags the reference grammar allows' => sub {
  my @allowed = (
    [ 'acme+my__app+1+test.sh',      'docker.io/acme/my__app:1' ],
    [ 'acme+my--app+1+test.sh',      'docker.io/acme/my--app:1' ],
    [ 'acme+my.app_x-y+1+test.sh',   'docker.io/acme/my.app_x-y:1' ],
    [ 'perl+5.40-Slim_X+test.sh',    'docker.io/library/perl:5.40-Slim_X' ],
    [ 'perl+_5+test.sh',             'docker.io/library/perl:_5' ],
    [ 'perl+'.('a' x 128).'+test.sh', 'docker.io/library/perl:'.('a' x 128) ],
    [ 'Registry.Example.org+acme+1+test.sh', 'Registry.Example.org/acme:1' ],
    [ ('a' x 237).'+1+test.sh',      'docker.io/library/'.('a' x 237).':1' ],
  );
  my $workspace = workspace_with(map { $_->[0] } @allowed);
  my ( $exit, $stdout, $stderr ) = run_plan($workspace);
  is $exit, 0, 'the plan is shown';
  is $stderr, '', 'without a complaint';
  my %image_of = map { ( split /\t/ )[4] => ( split /\t/ )[2] } split /\n/, $stdout;
  is $image_of{$_->[0]}, $_->[1], $_->[0].' runs in its reference' for @allowed;
};

subtest 'a job file is a regular file' => sub {
  my $workspace = workspace_with('linux+prepare.sh');
  $workspace->child('.cicd/linux+test.sh')->mkpath;
  assert_refused($workspace, 'directory linux+test.sh',
    'SimpiCI: not a regular file: linux+test.sh');
  $workspace = workspace_with('linux+prepare.sh');
  system('mkfifo', $workspace->child('.cicd/linux+build.sh')) == 0 or die 'mkfifo failed';
  assert_refused($workspace, 'fifo linux+build.sh',
    'SimpiCI: not a regular file: linux+build.sh');
};

done_testing;
