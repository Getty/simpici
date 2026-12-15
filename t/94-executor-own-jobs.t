#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Path::Tiny qw( path tempdir );

# The repository's own jobs under the executor, as a workflow without an
# image target runs them (.forgejo/workflows/ci.yml): the image build skips
# itself and the test phase starts. With a target the build job builds, and
# a build that fails keeps the later phases from starting.

umask 0077;

# docker as the executor finds it. A job in the docker:27 image runs for real
# with /bin/sh, with nothing but the environment the executor passes and in
# the workspace; every other job only records that it started. The job's own
# docker build is recorded and ends with TEST_BUILD_EXIT; anything else it
# calls docker for (info) answers nothing.
my $tools = tempdir;
my $docker = $tools->child('bin/docker');
$docker->parent->mkpath;
$docker->spew_utf8(<<'SCRIPT');
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == build ]]; then
  printf 'docker %s\n' "$*" >>"$TEST_TRACE"
  exit "${TEST_BUILD_EXIT:-0}"
fi
[[ "${1:-}" == run ]] || exit 0
cicd='' workspace='' image='' cmd='' env=()
args=("$@")
for ((i = 1; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -e) [[ "${args[i+1]}" == *=* ]] && env+=("${args[i+1]}"); i=$((i + 1)) ;;
    -v) case "${args[i+1]}" in
          *:/cicd:ro)      cicd="${args[i+1]%:/cicd:ro}" ;;
          *:/workspace:ro) workspace="${args[i+1]%:/workspace:ro}" ;;
        esac
        i=$((i + 1)) ;;
    --cidfile|--workdir|--label|--env-file) i=$((i + 1)) ;;
    /cicd/*) cmd="${args[i]}"; image="${args[i-1]}"; break ;;
  esac
done
base="${cmd##*/}"
if [[ "$image" != docker.io/library/docker:27 ]]; then
  printf '%s started\n' "$base" >>"$TEST_TRACE"
  exit 0
fi
rc=0
(cd "$workspace" && env -i PATH="$PATH" TEST_TRACE="$TEST_TRACE" \
  TEST_BUILD_EXIT="${TEST_BUILD_EXIT:-0}" "${env[@]}" \
  /bin/sh "$cicd/$base" /run/simpici/event.json) || rc=$?
printf '%s %s\n' "$base" "$rc" >>"$TEST_TRACE"
exit "$rc"
SCRIPT
$docker->chmod(0755);
local $ENV{PATH} = $docker->parent.':'.$ENV{PATH};
delete local $ENV{$_} for qw(
  CICD_IMAGE_REPOSITORY CICD_PUBLISH_IMAGE CICD_REGISTRY CICD_REGISTRY_USER
  CICD_REGISTRY_PASSWORD SIMPICI_PROVIDERS SIMPICI_SECRETS_DIR
);
local $ENV{CICD_COMMIT} = 'a' x 40;

my $executor = path('bin/simpici-executor')->absolute;
my @jobs = sort map { $_->basename } path('.cicd')->children(qr/\.sh\z/);
is \@jobs,
  [ 'docker+27+build.image.sh', 'docker+27+publish.image.sh', 'perl+5.40+test.unit.sh' ],
  'the repository has the three jobs this test expects';

# A workspace holding a copy of the repository's own jobs.
sub workspace {
  my $workspace = tempdir;
  $workspace->child('.cicd')->mkpath;
  for my $job (@jobs) {
    my $copy = path('.cicd', $job)->copy($workspace->child('.cicd', $job));
    $copy->chmod(0755);
  }
  return $workspace;
}

sub run_executor {
  my ( $workspace ) = @_;
  local $ENV{CICD_WORKSPACE} = "$workspace";
  local $ENV{RUNNER_TEMP} = "$workspace";
  local $ENV{TEST_TRACE} = $workspace->child('trace')->stringify;
  system('bash', '-c', 'exec "$0" >"$1" 2>"$2"', "$executor",
    $workspace->child('stdout')->stringify, $workspace->child('stderr')->stringify);
  return (
    $? >> 8,
    ( map { $workspace->child($_)->exists ? $workspace->child($_)->slurp_utf8 : '' }
      qw( trace stdout stderr ) ),
  );
}

subtest 'without an image target' => sub {
  my ( $exit, $trace, $stdout, $stderr ) = run_executor(workspace());
  is $exit, 0, 'the executor succeeds';
  is $trace,
    "docker+27+build.image.sh 78\nperl+5.40+test.unit.sh started\ndocker+27+publish.image.sh 78\n",
    'the build job skips, the test job starts, publish skips';
  like $stderr, qr{^SimpiCI: build/image -> skipped}m, 'build is reported skipped';
  like $stderr, qr{^SimpiCI: test/unit -> ok}m, 'test is reported ok';
  unlike $stderr, qr{phase build failed}, 'the build phase does not fail';
  like $stdout, qr{^\[build/image\] SimpiCI: no CICD_IMAGE_REPOSITORY; skipping image build$}m,
    'the build job names why it skips';
};

subtest 'with an image target' => sub {
  local $ENV{CICD_IMAGE_REPOSITORY} = 'Example/Repo';
  my ( $exit, $trace ) = run_executor(workspace());
  is $exit, 0, 'the executor succeeds';
  is $trace,
    'docker build --file Containerfile --tag example/repo:'.('a' x 40)." .\n"
    ."docker+27+build.image.sh 0\nperl+5.40+test.unit.sh started\ndocker+27+publish.image.sh 78\n",
    'the build job builds the lower-cased target at the commit';
};

subtest 'with an image target and a build that fails' => sub {
  local $ENV{CICD_IMAGE_REPOSITORY} = 'example/repo';
  local $ENV{TEST_BUILD_EXIT} = 3;
  my ( $exit, $trace, undef, $stderr ) = run_executor(workspace());
  is $exit, 1, 'the executor fails';
  is $trace,
    'docker build --file Containerfile --tag example/repo:'.('a' x 40)." .\n"
    ."docker+27+build.image.sh 3\n",
    'no job of a later phase starts';
  like $stderr, qr{^SimpiCI: phase build failed; later phases will not start$}m,
    'the executor names the phase it stopped at';
};

done_testing;
