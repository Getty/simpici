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
  [qw( name clone_url refs build_initial secrets jobs_dir interval timeout docker_phases secret_phases environment )],
  'the keys of an entry';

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
  my $config = { mode => 'dispatcher', root => "$root", repositories => [ repository() ] };
  is errors($config), [
    $e.'jobs_dir is a setting of local mode only',
    $e.'docker_phases is a setting of local mode only',
    $e.'secret_phases is a setting of local mode only',
    $e.'environment is a setting of local mode only',
  ], 'in dispatcher mode the settings a worker cannot be told of are refused, interval and timeout are not';
  $config->{repositories} = [ repository(map { $_ => undef } qw( jobs_dir docker_phases secret_phases environment )) ];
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
