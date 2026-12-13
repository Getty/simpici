#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use SimpiCI::App::Eventd;
use SimpiCI::Config;
use SimpiCI::Dispatcher;
use Carp qw( croak );
use JSON::MaybeXS;
use Path::Tiny qw( path tempdir );
use POSIX qw( WNOHANG );
use Scalar::Util qw( refaddr );
use Time::HiRes qw( sleep time );

# The settings of a repository entry beside its name and refs: a job
# directory, an interval, a timeout, the phases of the socket and of the
# secret file and an environment. simpicid --check holds them to their rules
# without repeating a value, and refuses in dispatcher mode what only a local
# run can follow.

umask 0077;
my $root = tempdir;
my $json = JSON::MaybeXS->new(canonical => 1);
my $leak = 's3cr3t-t0ken';
my $github_token = $root->child('github-status-token');
$github_token->spew_utf8("github-token\n");
my $missing_github_token = $root->child('missing-github-status-token');

sub github_status {
  my ( %override ) = @_;
  return { context => 'ocp-lab', token_file => "$github_token", repository => 'owner/lab', %override };
}

sub environment {
  my ( %override ) = @_;
  return { name => 'ocp', up => [ '/usr/local/libexec/lab-up', '--cluster', 'ocp' ],
    down => [ '/usr/local/libexec/lab-down' ], phases => [qw( test )], down_timeout => 1200, %override };
}

sub repository {
  my ( %override ) = @_;
  return { name => 'owner/lab', clone_url => '/srv/git/lab.git', refs => ['refs/heads/main'],
    jobs_dir => '.cicd-ocp', interval => 300, timeout => 14400, docker_phases => [qw( build test )],
    secret_phases => [qw( test publish )], environment => environment(), %override };
}

sub errors { [ ( SimpiCI::App::Eventd->check($_[0]) )[0]->@* ] }
sub warned { [ ( SimpiCI::App::Eventd->check($_[0]) )[1]->@* ] }

my $e = 'SimpiCI::App::Eventd repository owner/lab (repositories[0]): ';

#### What can be used

is [ SimpiCI::App::Eventd->check({ repositories => [ repository() ] }) ], [ [], [] ],
  'every setting of a repository is accepted in local mode';
is errors({ repositories => [ repository(docker_phases => [], secret_phases => [],
  environment => environment(down_timeout => undef)) ] }), [],
  'so are empty phase lists for the socket and the secret file, and an environment without down_timeout';
is errors({ repositories => [ repository(map { $_ => undef }
  qw( jobs_dir interval timeout docker_phases secret_phases environment )) ] }), [],
  'a JSON null counts as a setting that is not there';
is errors({ repositories => [ repository(jobs_dir => $_) ] }), [], 'jobs_dir '.$_.' is accepted'
  for qw( .cicd .cicd-ocp lab_jobs ci.d );
is [ SimpiCI::App::Eventd->repository_keys ],
  [qw( name clone_url refs build_initial secrets jobs_dir interval timeout docker_phases secret_phases environment github_status )],
  'the keys of an entry';
is [ SimpiCI::App::Eventd->check({ repositories => [ repository(
  clone_url => 'https://github.com/owner/lab.git', github_status => github_status(repository => undef)) ] }) ], [ [], [] ],
  'github_status derives its repository from a github.com clone URL';
for my $clone_url (
  'https://github.com:443/owner/lab.git',
  'ssh://git@github.com:22/owner/lab.git',
) {
  is [ SimpiCI::App::Eventd->check({ repositories => [ repository(
    clone_url => $clone_url, github_status => github_status(repository => undef)) ] }) ], [ [], [] ],
    'github_status derives its repository from a github.com clone URL with an explicit port';
}
is [ SimpiCI::App::Eventd->check({ repositories => [ repository(github_status => github_status(
  repository => 'other/project', api_url => 'https://github.example/api/v3',
  target_url => 'https://ci.example/runs/{run}')) ] }) ], [ [], [] ],
  'github_status accepts an explicit repository, enterprise API and run target template';
my $configured_github_status = github_status(repository => 'other/project');
my %github_runner_settings = SimpiCI::App::Eventd->runner_settings(repository(
  github_status => $configured_github_status));
is $github_runner_settings{github_status}, $configured_github_status,
  'the local runner receives github_status';
isnt refaddr($github_runner_settings{github_status}), refaddr($configured_github_status),
  'as a detached setting rather than the configuration object itself';

#### What cannot be used, without the value

my @cases = (
  [ 'a jobs_dir with a slash', { jobs_dir => 'jobs/'.$leak },
    'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."' ],
  [ 'a jobs_dir ".."', { jobs_dir => '..' },
    'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."' ],
  [ 'a jobs_dir "."', { jobs_dir => '.' },
    'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."' ],
  [ 'a jobs_dir that begins with "-"', { jobs_dir => '-'.$leak },
    'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."' ],
  [ 'a jobs_dir that is a list', { jobs_dir => [ '.cicd' ] },
    'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."' ],
  [ 'an interval of 0', { interval => 0 }, 'interval must be a positive integer' ],
  [ 'a timeout that is a word', { timeout => $leak }, 'timeout must be a positive integer' ],
  [ 'docker_phases with an unknown phase', { docker_phases => [ 'build', $leak ] },
    'docker_phases must be a list of the phases prepare, build, test, package, publish, deploy' ],
  [ 'secret_phases that are a string', { secret_phases => 'publish' },
    'secret_phases must be a list of the phases prepare, build, test, package, publish, deploy' ],
  [ 'an environment that is a string', { environment => $leak }, 'environment must be an object' ],
  [ 'an environment without a name', { environment => environment(name => undef) },
    'environment name must be 1 to 64 letters, digits, "_" and "-", beginning with a letter or digit' ],
  [ 'an environment whose name is a path', { environment => environment(name => '../'.$leak) },
    'environment name must be 1 to 64 letters, digits, "_" and "-", beginning with a letter or digit' ],
  [ 'an environment whose name has a dot', { environment => environment(name => 'ocp.lock') },
    'environment name must be 1 to 64 letters, digits, "_" and "-", beginning with a letter or digit' ],
  [ 'an up that is a string', { environment => environment(up => '/usr/local/libexec/lab-up '.$leak) },
    'environment up must be a list of strings that begins with an absolute path' ],
  [ 'an up with a relative program', { environment => environment(up => [ 'lab-up', $leak ]) },
    'environment up must be a list of strings that begins with an absolute path' ],
  [ 'a down that is empty', { environment => environment(down => []) },
    'environment down must be a list of strings that begins with an absolute path' ],
  [ 'an environment without phases', { environment => environment(phases => []) },
    'environment phases must be a list of at least one of the phases prepare, build, test, package, publish, deploy' ],
  [ 'an environment with an unknown phase', { environment => environment(phases => [ $leak ]) },
    'environment phases must be a list of at least one of the phases prepare, build, test, package, publish, deploy' ],
  [ 'a down_timeout that is a fraction', { environment => environment(down_timeout => 0.5) },
    'environment down_timeout must be a positive integer' ],
);
for my $case (@cases) {
  my ( $label, $override, $message ) = @$case;
  my ( $errors ) = SimpiCI::App::Eventd->check({ repositories => [ repository(%$override) ] });
  is $errors, [ $e.$message ], $label.' is refused';
  unlike join("\n", @$errors), qr/\Q$leak\E/, 'without the value';
}

my @github_cases = (
  [ 'a non-object status setting', $leak, 'github_status must be an object' ],
  [ 'a missing context', github_status(context => undef), 'github_status context is required' ],
  [ 'an unreadable token file', github_status(token_file => "$missing_github_token"),
    'github_status token_file must name a readable one-line token file' ],
  [ 'a repository that cannot be derived', github_status(repository => undef),
    'github_status repository must be owner/name or derivable from a github.com clone_url' ],
  [ 'an unsafe API URL', github_status(repository => 'owner/lab', api_url => 'http://'.$leak.'.example/api/v3'),
    'github_status api_url must be an HTTPS URL' ],
  [ 'an API URL with a query', github_status(repository => 'owner/lab',
      api_url => 'https://api.github.com?token='.$leak),
    'github_status api_url must be an HTTPS URL' ],
  [ 'an API URL with a fragment', github_status(repository => 'owner/lab',
      api_url => 'https://api.github.com#'.$leak),
    'github_status api_url must be an HTTPS URL' ],
  [ 'a target without its run placeholder', github_status(repository => 'owner/lab',
      target_url => 'https://'.$leak.'.example/runs/latest'),
    'github_status target_url must be a nonempty one-line template containing "{run}"' ],
);
for my $case (@github_cases) {
  my ( $label, $status, $message ) = @$case;
  my $found = errors({ repositories => [ repository(github_status => $status) ] });
  is $found, [ $e.$message ], $label.' is refused';
  unlike join("\n", @$found), qr/\Q$leak\E|\Q$missing_github_token\E|github-token/,
    'without the token, token path or another configured value';
}
is errors({ repositories => [ repository(
  clone_url => 'https://github.com.example:443/owner/lab.git',
  github_status => github_status(repository => undef)) ] }), [
  $e.'github_status repository must be owner/name or derivable from a github.com clone_url',
], 'a host whose name only begins with github.com is not used for repository derivation';
my $github_warning = 'SimpiCI::App::Eventd repository owner/lab (repositories[0]), github_status: ';
is warned({ repositories => [ repository(github_status => github_status(repository => 'owner/lab',
  response_body => $leak)) ] }), [ $github_warning.'unknown key response_body' ],
  'an unknown github_status key is warned without its value';

is errors({ repositories => [ repository(environment => { name => 'ocp' }) ] }), [
  $e.'environment up must be a list of strings that begins with an absolute path',
  $e.'environment down must be a list of strings that begins with an absolute path',
  $e.'environment phases must be a list of at least one of the phases prepare, build, test, package, publish, deploy',
], 'every mistake of an environment is named';
my $w = 'SimpiCI::App::Eventd repository owner/lab (repositories[0]), environment: ';
is warned({ repositories => [ repository(environment => environment(cleanup => [ '/bin/true' ],
  "x\e[2J" => $leak)) ] }), [ $w.'unknown key cleanup', $w.'unknown key ?' ],
  'a key of an environment that nothing reads gets a warning, named if it is a word';

#### Dispatcher mode

{
  my $config = { mode => 'dispatcher', root => "$root", repositories => [ repository(
    github_status => github_status(repository => 'owner/lab')) ] };
  is errors($config), [
    $e.'jobs_dir is a setting of local mode only',
    $e.'docker_phases is a setting of local mode only',
    $e.'secret_phases is a setting of local mode only',
    $e.'environment is a setting of local mode only',
    $e.'github_status is a setting of local mode only',
  ], 'in dispatcher mode the settings a worker cannot be told of are refused, interval and timeout are not';
  $config->{repositories} = [ repository(map { $_ => undef }
    qw( jobs_dir docker_phases secret_phases environment github_status )) ];
  is [ SimpiCI::App::Eventd->check($config) ], [ [], [] ], 'without them the entry is accepted';
  $config->{repositories}[0]{timeout} = 'soon';
  is errors($config), [ $e.'timeout must be a positive integer' ],
    'an entry timeout that cannot be used is said once, though the dispatcher refuses it too';
  is [ SimpiCI::Dispatcher->problems($config) ],
    [ 'SimpiCI::Dispatcher repository owner/lab (repositories[0]): timeout must be a positive integer' ],
    'which simpici-dispatch does for a claim, in the same words';
}

#### simpicid --check

{
  my $file = $root->child('check.json');
  $file->spew_utf8($json->encode({ root => $root->child('state')->stringify,
    repositories => [ repository(interval => -1, environment => environment(up => [ $leak ])) ] }));
  my $output = $root->child('output');
  my $pid = fork;
  croak 'fork failed' unless defined $pid;
  unless ($pid) {
    open STDOUT, '>', "$output" or POSIX::_exit(97);
    open STDERR, '>&', \*STDOUT or POSIX::_exit(97);
    exec $^X, '-I'.path('lib')->absolute, path('bin/simpicid')->absolute->stringify,
      '--check', '--config', "$file" or POSIX::_exit(98);
  }
  my $deadline = time + 60;
  my $ended;
  sleep 0.02 until ( $ended = waitpid($pid, WNOHANG) ) != 0 || time > $deadline;
  kill 'KILL', $pid unless $ended;
  is $? >> 8, 1, 'simpicid --check exits with 1';
  is $output->slurp_utf8,
    'simpicid: '.$e.'interval must be a positive integer'."\n"
    .'simpicid: '.$e.'environment up must be a list of strings that begins with an absolute path'."\n",
    'with a line for each mistake and nothing of the values';
  ok !$root->child('state')->exists, 'and writes nothing';
}

done_testing;
