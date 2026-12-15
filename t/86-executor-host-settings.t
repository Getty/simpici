#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Path::Tiny qw( path tempdir );
use Socket qw( AF_UNIX SOCK_STREAM pack_sockaddr_un );

# The entry point decides where the jobs of a checkout are and which phases
# get the Docker socket, the secret file of their phase and the directory of
# an environment. Unset, each of these is what it was before it was a
# setting; a value the executor cannot use ends it before any provider runs.

my $executor = path('bin/simpici-executor')->absolute->stringify;
my @phases = qw( prepare build test package publish deploy );

# A workspace with one job in every phase, in .cicd and in .cicd-lab, a
# secret file for every phase and a socket the executor can mount.
sub workspace {
  my $root = tempdir;
  $root->child($_)->mkpath for qw( .cicd .cicd-lab bin tmp secrets environment );
  for my $phase (@phases) {
    $root->child('.cicd/linux+'.$phase.'.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
    $root->child('.cicd-lab/linux+'.$phase.'.lab.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
    $root->child('secrets/'.$phase.'.env')->spew_utf8('CICD_'.uc($phase)."_VALUE=1\n");
  }
  $root->child('environment/env')->spew_utf8("LAB_HOST=lab.example\n");
  # The socket of the daemon the executor talks to, and the socket of another.
  for my $name (qw( docker.sock other.sock colon:docker.sock )) {
    socket(my $socket, AF_UNIX, SOCK_STREAM, 0) or die 'socket: '.$!;
    bind($socket, pack_sockaddr_un($root->child($name)->stringify)) or die 'bind: '.$!;
  }
  # What each container was started with, one line each: the provider as
  # "provider", a job as phase/job with the socket (socket=yes for
  # docker.sock, socket=other for any other), the secret file, the
  # environment mount, CICD_ENVIRONMENT and the registry password. The
  # endpoint of the active context is TEST_CONTEXT_HOST.
  my $docker = $root->child('bin/docker');
  $docker->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == context && "${2:-}" == inspect ]]; then
  printf '%s\n' "${TEST_CONTEXT_HOST:-}"
  exit 0
fi
[[ "${1:-}" == run ]] || exit 0
phase='' job='' socket=no secrets=no environment=no variable=no registry=no provider=no
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    CICD_PHASE=*) phase="${args[i]#*=}" ;;
    CICD_JOB=*) job="${args[i]#*=}" ;;
    CICD_PROVIDER_OUT=*) provider=yes ;;
    CICD_ENVIRONMENT=/environment) variable=yes ;;
    CICD_REGISTRY_PASSWORD) registry=yes ;;
    --env-file) [[ "${args[i+1]}" == "$TEST_SECRETS"/*.env ]] && secrets=yes ;;
    -v) case "${args[i+1]}" in
          "$TEST_SOCKET:/var/run/docker.sock") socket=yes ;;
          *:/var/run/docker.sock) socket=other ;;
          "$TEST_ENVIRONMENT:/environment:ro") environment=yes ;;
          *:/environment*) environment=wrong ;;
        esac ;;
  esac
done
if [[ "$provider" == yes ]]; then
  printf 'provider\n' >> "$TEST_TRACE"
  exit 0
fi
printf '%s/%s socket=%s secrets=%s environment=%s variable=%s registry=%s\n' \
  "$phase" "$job" "$socket" "$secrets" "$environment" "$variable" "$registry" >> "$TEST_TRACE"
SCRIPT
  $docker->chmod(0755);
  return $root;
}

sub execute {
  my ( $root, %environment ) = @_;
  local $ENV{PATH} = $root->child('bin').':'.$ENV{PATH};
  local $ENV{CICD_WORKSPACE} = "$root";
  local $ENV{RUNNER_TEMP} = $root->child('tmp')->stringify;
  local $ENV{SIMPICI_PROVIDERS} = 'example.org/provider@sha256:deadbeef';
  local $ENV{SIMPICI_CONCURRENCY} = 1;
  local $ENV{SIMPICI_SECRETS_DIR} = $root->child('secrets')->stringify;
  local $ENV{DOCKER_HOST} = 'unix://'.$root->child('docker.sock');
  local $ENV{TEST_SOCKET} = $root->child('docker.sock')->stringify;
  local $ENV{TEST_SECRETS} = $root->child('secrets')->stringify;
  local $ENV{TEST_ENVIRONMENT} = $root->child('environment')->stringify;
  local $ENV{TEST_TRACE} = $root->child('trace')->stringify;
  delete local @ENV{qw( SIMPICI_INSTANCE SIMPICI_JOBS_DIR SIMPICI_DOCKER_PHASES SIMPICI_SECRET_PHASES
    SIMPICI_ENVIRONMENT_DIR SIMPICI_ENVIRONMENT_PHASES )};
  local @ENV{ keys %environment } = values %environment;
  # undef unsets a variable for the executor.
  delete $ENV{$_} for grep { !defined $environment{$_} } keys %environment;
  my $output = qx{bash "$executor" 2>&1};
  my $status = $? >> 8;
  my $trace = $root->child('trace');
  my @trace = $trace->is_file ? $trace->lines_utf8({ chomp => 1 }) : ();
  $trace->remove;
  return ( $status, $output, \@trace );
}

# The line of the trace for each phase, without the provider.
sub by_phase {
  my ( $trace ) = @_;
  return { map { m{\A([a-z]+)/} ? ( $1 => $_ ) : () } @$trace };
}

subtest 'without the settings' => sub {
  my $root = workspace();
  my ( $status, $output, $trace ) = execute($root);
  is $status, 0, 'the run succeeds' or diag $output;
  is $trace, [
    'provider',
    'prepare/linux socket=no secrets=no environment=no variable=no registry=no',
    'build/linux socket=yes secrets=no environment=no variable=no registry=no',
    'test/linux socket=no secrets=no environment=no variable=no registry=no',
    'package/linux socket=no secrets=no environment=no variable=no registry=no',
    'publish/linux socket=yes secrets=yes environment=no variable=no registry=yes',
    'deploy/linux socket=no secrets=yes environment=no variable=no registry=yes',
  ], 'the jobs of .cicd run, build and publish get the socket, publish and deploy the secret file';
  my ( undef, undef, $explicit ) = execute($root, SIMPICI_JOBS_DIR => '.cicd',
    SIMPICI_DOCKER_PHASES => 'build publish', SIMPICI_SECRET_PHASES => 'publish deploy');
  is $explicit, $trace, 'which is what the settings give with these values';
};

subtest 'a job directory' => sub {
  my $root = workspace();
  my ( $status, $output, $trace ) = execute($root, SIMPICI_JOBS_DIR => '.cicd-lab');
  is $status, 0, 'the run succeeds' or diag $output;
  is [ map { m{\A[a-z]+/([a-z]+) } ? $1 : () } @$trace ], [ ('lab') x 6 ],
    'only the jobs of that directory run, none of .cicd';

  $root->child('.cicd-lab')->remove_tree;
  ( $status, $output, $trace ) = execute($root, SIMPICI_JOBS_DIR => '.cicd-lab');
  is $status, 127, 'a directory the checkout does not have is no job';
  like $output, qr{^SimpiCI: no \.cicd-lab/\*\.sh jobs from the checkout or any provider$}m,
    'and the message names it';

  my $elsewhere = tempdir;
  $elsewhere->child('linux+test.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
  symlink "$elsewhere", $root->child('.cicd-lab')->stringify or die 'symlink: '.$!;
  ( $status, $output, $trace ) = execute($root, SIMPICI_JOBS_DIR => '.cicd-lab');
  is [ $status, $trace ], [ 64, [] ], 'a job directory that is a symbolic link ends the executor before the provider';
  like $output, qr/^SimpiCI: SIMPICI_JOBS_DIR is a symbolic link$/m, 'and names the setting';
  unlike $output, qr/\.cicd-lab/, 'without the directory setting';
};

subtest 'phases of the socket, the secret file and the environment' => sub {
  my $root = workspace();
  my ( $status, $output, $trace ) = execute($root, SIMPICI_DOCKER_PHASES => 'test',
    SIMPICI_SECRET_PHASES => 'test deploy', SIMPICI_ENVIRONMENT_DIR => $root->child('environment')->stringify,
    SIMPICI_ENVIRONMENT_PHASES => 'test package');
  is $status, 0, 'the run succeeds' or diag $output;
  is by_phase($trace), {
    prepare => 'prepare/linux socket=no secrets=no environment=no variable=no registry=no',
    build   => 'build/linux socket=no secrets=no environment=no variable=no registry=no',
    test    => 'test/linux socket=yes secrets=yes environment=yes variable=yes registry=no',
    package => 'package/linux socket=no secrets=no environment=yes variable=yes registry=no',
    publish => 'publish/linux socket=no secrets=no environment=no variable=no registry=yes',
    deploy  => 'deploy/linux socket=no secrets=yes environment=no variable=no registry=yes',
  }, 'each in exactly the phases named, the registry variables in publish and deploy alone';

  ( $status, $output, $trace ) = execute($root, SIMPICI_DOCKER_PHASES => '', SIMPICI_SECRET_PHASES => '');
  is $status, 0, 'empty lists are accepted' or diag $output;
  ok !( grep { /socket=yes|secrets=yes/ } @$trace ), 'and give the socket and the secret file to no phase';

  ( $status, $output, $trace ) = execute($root, SIMPICI_ENVIRONMENT_PHASES => 'test');
  is $status, 0, 'phases without a directory' or diag $output;
  ok !( grep { /environment=yes|variable=yes/ } @$trace ), 'mount nothing';
};

# The socket a job gets is the one of the daemon the executor itself talks
# to: DOCKER_HOST, else the endpoint of the active Docker context, else the
# default socket. An endpoint that is not a Unix socket mounts none, and
# never the socket of another daemon in its place.
subtest 'the socket of the daemon the executor talks to' => sub {
  my $root = workspace();
  my $socket = $root->child('docker.sock')->stringify;
  my $other = 'unix://'.$root->child('other.sock');
  my %mounted = map { $_ => 1 } qw( build publish );
  my $sockets = sub {
    my ( $trace ) = @_;
    my $phases = by_phase($trace);
    return { map { $_ => ( $phases->{$_} // '' ) =~ /socket=(\w+)/ ? $1 : 'missing' } @phases };
  };
  my $expect = sub {
    my ( $value ) = @_;
    return { map { $_ => $mounted{$_} ? $value : 'no' } @phases };
  };
  my $default = -S '/var/run/docker.sock' ? 'other' : 'no';
  note '/var/run/docker.sock on this host: '.( $default eq 'other' ? 'a socket' : 'none' );
  my @cases = (
    [ 'a unix DOCKER_HOST', { TEST_CONTEXT_HOST => $other }, 'yes' ],
    [ 'a tcp DOCKER_HOST, with the context on another unix socket',
      { DOCKER_HOST => 'tcp://127.0.0.1:2375', TEST_CONTEXT_HOST => $other }, 'no' ],
    [ 'a tcp DOCKER_HOST, without a context',
      { DOCKER_HOST => 'tcp://127.0.0.1:2375' }, 'no' ],
    [ 'an ssh DOCKER_HOST', { DOCKER_HOST => 'ssh://ci@build.example' }, 'no' ],
    [ 'a unix DOCKER_HOST that is no socket',
      { DOCKER_HOST => 'unix://'.$root->child('secrets'), TEST_CONTEXT_HOST => $other }, 'no' ],
    [ 'no DOCKER_HOST, a context on a unix socket',
      { DOCKER_HOST => undef, TEST_CONTEXT_HOST => 'unix://'.$socket }, 'yes' ],
    [ 'no DOCKER_HOST, a context on tcp',
      { DOCKER_HOST => undef, TEST_CONTEXT_HOST => 'tcp://127.0.0.1:2375' }, 'no' ],
    [ 'no DOCKER_HOST, a context on ssh',
      { DOCKER_HOST => undef, TEST_CONTEXT_HOST => 'ssh://ci@build.example' }, 'no' ],
    [ 'no DOCKER_HOST and no context: the default socket', { DOCKER_HOST => undef }, $default ],
    # A relative path would reach docker run -v as the name of a volume.
    [ 'a unix DOCKER_HOST with a relative path',
      { DOCKER_HOST => 'unix://'.path($socket)->relative('.'), TEST_CONTEXT_HOST => $other }, 'no' ],
    # docker run -v would split the path at its ":".
    [ 'a unix DOCKER_HOST with ":" in its path',
      { DOCKER_HOST => 'unix://'.$root->child('colon:docker.sock'), TEST_CONTEXT_HOST => $other }, 'no' ],
    [ 'no DOCKER_HOST, a context on a unix socket with ":" in its path',
      { DOCKER_HOST => undef, TEST_CONTEXT_HOST => 'unix://'.$root->child('colon:docker.sock') }, 'no' ],
  );
  for my $case (@cases) {
    my ( $label, $settings, $value ) = @$case;
    my ( $status, $output, $trace ) = execute($root, %$settings);
    is $status, 0, $label.': the run succeeds' or diag $output;
    is $sockets->($trace), $expect->($value),
      $label.': '.( $value eq 'no' ? 'no phase gets a socket'
        : $value eq 'yes' ? 'its socket in build and publish alone'
        : 'the default socket in build and publish alone' );
  }
};

# Whitespace-separated means every whitespace, a line end as well: a value
# written over several lines must not lose what follows its first line.
subtest 'lists over several lines' => sub {
  my $root = workspace();
  my ( $status, $output, $trace ) = execute($root,
    SIMPICI_PROVIDERS => "example.org/one\nexample.org/two",
    SIMPICI_DOCKER_PHASES => "test\npackage", SIMPICI_SECRET_PHASES => "\nprepare\ntest\n",
    SIMPICI_ENVIRONMENT_DIR => $root->child('environment')->stringify,
    SIMPICI_ENVIRONMENT_PHASES => "build\n\tdeploy");
  is $status, 0, 'the run succeeds' or diag $output;
  is [ grep { $_ eq 'provider' } @$trace ], [ ('provider') x 2 ], 'both providers run';
  is by_phase($trace), {
    prepare => 'prepare/linux socket=no secrets=yes environment=no variable=no registry=no',
    build   => 'build/linux socket=no secrets=no environment=yes variable=yes registry=no',
    test    => 'test/linux socket=yes secrets=yes environment=no variable=no registry=no',
    package => 'package/linux socket=yes secrets=no environment=no variable=no registry=no',
    publish => 'publish/linux socket=no secrets=no environment=no variable=no registry=yes',
    deploy  => 'deploy/linux socket=no secrets=no environment=yes variable=yes registry=yes',
  }, 'and every phase of every list counts';
};

subtest 'values the executor cannot use' => sub {
  my $root = workspace();
  my $environment = $root->child('environment')->stringify;
  my @cases = (
    [ 'a path as job directory', { SIMPICI_JOBS_DIR => 'jobs/lab' }, qr/^SimpiCI: invalid SIMPICI_JOBS_DIR: /, 'jobs/lab' ],
    [ '".." in the job directory', { SIMPICI_JOBS_DIR => 'a..b' }, qr/^SimpiCI: invalid SIMPICI_JOBS_DIR: /, 'a..b' ],
    [ 'the checkout as job directory', { SIMPICI_JOBS_DIR => '.' }, qr/^SimpiCI: invalid SIMPICI_JOBS_DIR: / ],
    [ 'a job directory that begins with "-"', { SIMPICI_JOBS_DIR => '-cicd' }, qr/^SimpiCI: invalid SIMPICI_JOBS_DIR: /, '-cicd' ],
    [ 'an unknown phase for the socket', { SIMPICI_DOCKER_PHASES => 'build lab' },
      qr/^SimpiCI: SIMPICI_DOCKER_PHASES names a phase that does not exist$/, 'lab' ],
    [ 'an unknown phase for the secret file', { SIMPICI_SECRET_PHASES => 'Publish' },
      qr/^SimpiCI: SIMPICI_SECRET_PHASES names a phase that does not exist$/, 'Publish' ],
    [ 'an unknown phase for the environment', { SIMPICI_ENVIRONMENT_PHASES => 'everything' },
      qr/^SimpiCI: SIMPICI_ENVIRONMENT_PHASES names a phase that does not exist$/, 'everything' ],
    [ 'a relative environment directory', { SIMPICI_ENVIRONMENT_DIR => 'environment', SIMPICI_ENVIRONMENT_PHASES => 'test' },
      qr/^SimpiCI: SIMPICI_ENVIRONMENT_DIR must be the absolute path of a directory$/ ],
    [ 'an environment directory that is not there', { SIMPICI_ENVIRONMENT_DIR => $environment.'-gone',
      SIMPICI_ENVIRONMENT_PHASES => 'test' }, qr/^SimpiCI: SIMPICI_ENVIRONMENT_DIR must be the absolute path of a directory$/ ],
    [ 'an environment directory without phases', { SIMPICI_ENVIRONMENT_DIR => $environment },
      qr/^SimpiCI: SIMPICI_ENVIRONMENT_DIR needs SIMPICI_ENVIRONMENT_PHASES$/ ],
    # A relative workspace would reach docker run -v as the name of a volume,
    # and a rootful daemon would create a workspace that is not there.
    [ 'a relative workspace', { CICD_WORKSPACE => 'checkout-relative' },
      qr/^SimpiCI: the workspace must be the absolute path of a directory$/, 'checkout-relative' ],
    [ 'a workspace that is not there', { CICD_WORKSPACE => $root->child('checkout-gone')->stringify },
      qr/^SimpiCI: the workspace must be the absolute path of a directory$/, 'checkout-gone' ],
    [ 'a relative hosted workspace', { CICD_WORKSPACE => undef, GITHUB_WORKSPACE => 'checkout-relative' },
      qr/^SimpiCI: the workspace must be the absolute path of a directory$/, 'checkout-relative' ],
  );
  for my $case (@cases) {
    my ( $label, $settings, $message, $value ) = @$case;
    my ( $status, $output, $trace ) = execute($root, %$settings);
    is [ $status, $trace ], [ 64, [] ], $label.' ends the executor with 64 before any provider';
    like $output, $message, 'and says why';
    unlike $output, qr/\Q$value\E/, 'without the value' if defined $value;
  }
};

# docker run -v splits its argument at every ":": a host path with one would
# be mounted from somewhere else, or be refused by docker only when its job
# starts, after earlier phases. Such a path ends the executor before any
# provider runs, before its temporary directory is made, and the line names
# the setting, not the path.
subtest 'a host path with ":"' => sub {
  my $root = workspace();
  my $colon = $root->child('host:lab');
  $colon->child('.cicd')->mkpath;
  $colon->child('.cicd/linux+test.sh')->spew_utf8("#!/bin/sh\nexit 0\n");
  my $made = sub { [ grep { $_->basename =~ /\Asimpici\./ } $colon->children ] };
  my $because = qr/contains ":", which docker run -v would split$/;
  my @cases = (
    [ 'a workspace', { CICD_WORKSPACE => "$colon" }, qr/^SimpiCI: the workspace $because/m ],
    [ 'a hosted workspace', { CICD_WORKSPACE => undef, GITHUB_WORKSPACE => "$colon" },
      qr/^SimpiCI: the workspace $because/m ],
    [ 'RUNNER_TEMP', { RUNNER_TEMP => "$colon" }, qr/^SimpiCI: RUNNER_TEMP $because/m ],
    [ 'TMPDIR without RUNNER_TEMP', { RUNNER_TEMP => undef, TMPDIR => "$colon" },
      qr/^SimpiCI: TMPDIR $because/m ],
    [ 'an environment directory', { SIMPICI_ENVIRONMENT_DIR => "$colon", SIMPICI_ENVIRONMENT_PHASES => 'test' },
      qr/^SimpiCI: SIMPICI_ENVIRONMENT_DIR $because/m ],
  );
  for my $case (@cases) {
    my ( $label, $settings, $message ) = @$case;
    my ( $status, $output, $trace ) = execute($root, %$settings);
    is [ $status, $trace ], [ 64, [] ], $label.' with ":" ends the executor with 64 before any provider';
    like $output, $message, 'and names the setting';
    unlike $output, qr/host:lab/, 'without the value';
    is $made->(), [], 'and makes no temporary directory in it';
  }

  # A secret file is no -v mount but --env-file, whose path docker takes whole.
  my $secrets = $root->child('secrets:lab');
  $secrets->mkpath;
  $secrets->child($_.'.env')->spew_utf8("CICD_VALUE=1\n") for @phases;
  my ( $status, $output, $trace ) = execute($root, SIMPICI_SECRETS_DIR => "$secrets", TEST_SECRETS => "$secrets");
  is $status, 0, 'a secrets directory with ":" is used' or diag $output;
  is [ map { /secrets=(\w+)/ ? $1 : () } @{ $trace } ], [ qw( no no no no yes yes ) ],
    'and publish and deploy get their secret file from it';
};

done_testing;
