# SimpiCI

**A filename. A container. A shell script. Your CI.**

SimpiCI is a small Git-aware CI runner for people who want to understand their
builds without learning another pipeline language.

```text
.cicd/
├── linux+prepare.lint.sh      → first: lint shell scripts
├── perl+5.40+test.sh          → then: test on Perl 5.40
├── perl+5.42+test.sh          → alongside it: test on Perl 5.42
└── linux+package.archive.sh  → finally: create an archive
```

The filename selects the image, phase and job. The contents are your ordinary
shell script. No build-step YAML, matrix language or template inheritance.
GitHub and Forgejo need only a small workflow to get started; the native
**`simpicid`** can poll repositories instead.

> **Current status:** The executor, native CLI, polling daemon, GitHub webhook
> relay, SSH worker and GitHub/Forgejo action are available. Automatic branch
> protection checks and `.cicd/policy.json` are **agreed designs, not
> implemented features**.
> Adding that file does not protect a run today.

**Get started:** [Quickstart](#quickstart) · [GitHub](#github) · [Native daemon](#native-daemon)

**Explore:** [Jobs and phases](#jobs-and-phases) · [Recipes](#recipes) ·
[Providers](#providers) · [Branch protection](#branch-protection-and-policy) ·
[Operations](deploy/README.md)

## Choose your entry point

| You want to … | Use … | What happens? |
| --- | --- | --- |
| Try `.cicd` in your current checkout | `simpici-executor` | Runs jobs from the existing working directory. |
| Build a specific Git commit | `simpici --event …` | Creates a fresh, exact checkout and a native report. |
| Run your own CI without hosted Actions | `simpicid --config …` | Polls configured refs and builds new revisions. |
| Wake internal GitHub pollers without forwarding hooks | `simpici-relay` | Verifies pushes and sends bounded UDP pokes; `simpicid` still polls Git. |
| Use GitHub or Forgejo Actions | The composite action | Uses the hosted runner's checkout and infrastructure. |
| Build on a separate VM | Dispatcher + `simpici-worker` | Persists jobs; the worker retrieves them over restricted SSH. |

**Same job contract, different infrastructure:** Every entry point uses the
same shell executor. Hosted runs do not automatically have the native store,
its deduplication or its static reports.

The native service is **Perl**; the container executor is **Bash**. Your jobs
can use any language for which you have a suitable container image.

## Quickstart

### 1. Add your first job

In the existing Git repository you want to build, with at least one commit:

```sh
mkdir -p .cicd
cat > .cicd/linux+test.smoke.sh <<'JOB'
#!/bin/sh
set -eu
printf 'Building commit %s\n' "$CICD_COMMIT"
test -e "$CICD_WORKSPACE/.git"
printf 'Checkout is available.\n'
JOB
chmod +x .cicd/linux+test.smoke.sh
```

`linux` is an alias for `docker.io/library/debian:latest`. `test` is the phase;
`smoke` is your chosen job name. Replace the script body with your project's
actual tests when you are ready.

### 2. Plan and run locally

The host needs Bash 4.3 or newer, Git and standard Unix tools. Actual jobs also
need the Docker CLI and access to a Docker daemon. Clone SimpiCI once into a
separate directory, for example:

```sh
SIMPICI_TOOLS="$HOME/src/simpici"
git clone https://github.com/Getty/simpici.git "$SIMPICI_TOOLS"
```

Still from the root of the repository you want to build:

```sh
# Show the plan only; explicitly disable providers.
CICD_SOURCE=manual CICD_COMMIT="$(git rev-parse HEAD)" \
CICD_WORKSPACE="$PWD" SIMPICI_PROVIDERS='' SIMPICI_PLAN_ONLY=true \
  "$SIMPICI_TOOLS/bin/simpici-executor"

# Run the jobs in Docker.
CICD_SOURCE=manual CICD_COMMIT="$(git rev-parse HEAD)" \
CICD_WORKSPACE="$PWD" SIMPICI_PROVIDERS='' SIMPICI_CONCURRENCY=2 \
  "$SIMPICI_TOOLS/bin/simpici-executor"
```

**Important:** `SIMPICI_PLAN_ONLY=true` does not prevent configured providers
from running. A container-free plan must also set `SIMPICI_PROVIDERS=''`.

The direct executor uses your existing checkout, including local changes.
For a fresh checkout of an exact commit, use the [native CLI](#build-one-commit).
Remote builds require you to commit and push the jobs with their executable
bits set.

## GitHub

### CI without publishing credentials

Add `.github/workflows/ci.yml` to the target repository:

```yaml
name: CI
on:
  push:
  pull_request:

permissions:
  contents: read

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6
        with:
          persist-credentials: false
      - uses: Getty/simpici/action@main
        env:
          SIMPICI_CONCURRENCY: "2"
```

The action executes the checked-out repository's `.cicd` jobs. It does not
install persistent runner infrastructure for you. The `@main` references are
convenient for trying it out; pin actions to reviewed commit SHAs for controlled
updates.

**Fork PRs need disposable, isolated runners.** Jobs are executable code.
Build and publish jobs receive an available Docker socket, so a read-only
checkout is not a security boundary around the runner host. Do not run
untrusted PRs on a persistent VM with production access.

### The bundled reusable workflow

For **trusted pushes** that need registry access, there is also this entry
point:

```yaml
name: Release CI
on:
  push:
    branches: [main]

jobs:
  simpici:
    permissions:
      contents: read
      packages: write
    uses: Getty/simpici/.github/workflows/simpici.yml@main
    with:
      concurrency: "2"
```

This workflow supplies the GitHub token as a GHCR credential. It is not an
implementation of SimpiCI's planned branch policy. For tests alone, the first
example grants fewer permissions.

## Jobs and phases

### A filename defines a job

```text
<image>+<phase>[.<job>].sh
```

| File | Image | Phase | Job |
| --- | --- | --- | --- |
| `linux+prepare.lint.sh` | `docker.io/library/debian:latest` | `prepare` | `lint` |
| `perl+5.40+test.sh` | `docker.io/library/perl:5.40` | `test` | `perl+5.40` |
| `node+22+test.frontend.sh` | `docker.io/library/node:22` | `test` | `frontend` |
| `application+dingens+13+build.sh` | `docker.io/application/dingens:13` | `build` | `application+dingens+13` |
| `ghcr.io+acme+builder+3+package.tar.sh` | `ghcr.io/acme/builder:3` | `package` | `tar` |

A `+` separates image components because `/` cannot be part of a filename.
Short aliases such as `linux`, `perl`, `node` and `python` are supported.
Explicit version tags give you more control, but registry tags are still
mutable and do not guarantee reproducible images.

**Job names must be unique within a phase**, even across different images.
For a version matrix, leaving out the explicit job name is particularly handy:

```sh
cp .cicd/perl+5.40+test.sh .cicd/perl+5.42+test.sh
```

### Six phases, one fixed order

```text
prepare → build → test → package → publish → deploy
```

- By default, at most **two jobs run concurrently** within a phase.
- `SIMPICI_CONCURRENCY` changes the limit; `1` runs jobs serially.
- The next phase starts only after the current phase has finished.
- Exit **0** means success, **78** means deliberately skipped; any other exit
  code fails the phase and prevents later phases from starting.
- All jobs in the current phase still run. Failures are evaluated after the
  entire phase batch, not as an immediate fail-fast interruption.

The image must provide the interpreter named in the shebang. SimpiCI executes
the executable script directly; it does not install Bash into an Alpine image
or automatically override the image's `ENTRYPOINT`.

### Read here, write there

| Location | Contract |
| --- | --- |
| `$CICD_WORKSPACE` | Read-only checkout; also the job's working directory |
| `$CICD_ROOT` | Effective `.cicd` job plan, including provider files |
| `$CICD_OUTPUT` | This job's private, writable working directory |
| `$CICD_ARTIFACTS` | This job's writable artifact directory; later phases read it through `$CICD_INPUTS` |
| `$CICD_INPUTS` | Read-only artifacts of earlier phases: `$CICD_INPUTS/<phase>/<job>/` |

Many tools write into the project directory. Before running `npm ci`,
`cargo test`, `dzil test` or similar commands, copy the checkout:

```sh
cp -a "$CICD_WORKSPACE"/. "$CICD_OUTPUT/src"
cd "$CICD_OUTPUT/src"
```

**Artifacts flow forward, phase by phase.** A job sees the artifacts of every
job from an *earlier* phase under `$CICD_INPUTS/<phase>/<job>/`, read-only.
Jobs of the same phase do not see each other, and `$CICD_OUTPUT` stays private.
A job that wrote nothing, such as a skipped one, leaves an empty directory, and
in the first phase that has jobs `$CICD_INPUTS` does not exist at all, so check
for the file you need. This works within one run on one machine; there is no
upload to the dispatcher and no transfer between workers. Keep `RUNNER_TEMP`
and `TMPDIR` outside the checkout so copies and archives do not accidentally
include their own temporary output.

See the [executor reference](docs/executor.md) for job variables, executor
settings and status details.

## Recipes

Each example is a complete file. Remember to run `chmod +x` afterwards.
The versions are examples, not a list of built-in toolchains.

### Node: install dependencies and run tests

File: `.cicd/node+22+test.sh`. Requires `package-lock.json` and a `test` script
in `package.json`.

```sh
#!/bin/sh
set -eu
cp -a "$CICD_WORKSPACE"/. "$CICD_OUTPUT/src"
cd "$CICD_OUTPUT/src"
npm ci
npm test
```

For a second Node version, copy the file to `.cicd/node+24+test.sh`.
That is the entire matrix.

### Perl: CPAN dependencies and tests

File: `.cicd/perl+5.40+test.sh`. Requires a dependency description supported by
`cpanm`, such as `cpanfile`, and tests under `t/`.

```sh
#!/bin/sh
set -eu
cp -a "$CICD_WORKSPACE"/. "$CICD_OUTPUT/src"
cd "$CICD_OUTPUT/src"
cpanm --installdeps --notest .
prove -lr t/
```

### Save a source archive

File: `.cicd/linux+package.source.sh`.

```sh
#!/bin/sh
set -eu
tar --exclude=./.git -czf "$CICD_ARTIFACTS/source.tar.gz" \
  -C "$CICD_WORKSPACE" .
```

The file ends up in **this job's** artifact directory. A `publish` or `deploy`
job of the same run reads it as `$CICD_INPUTS/package/source/source.tar.gz`.
There is no automatic download link.

### Deliberately skip a job

```sh
#!/bin/sh
set -eu
[ "$CICD_EVENT" = push ] || exit 78
[ "$CICD_REF" = refs/heads/main ] || exit 78
printf 'This step is intended only for pushes to main.\n'
```

This is a decision made by the script, **not access control**. An untrusted
script could remove the guard. The trusted entry point must restrict
credentials independently.

**More complete examples:** [Python, Rust, Go, Ruby, shell linting,
container builds/publishing and a custom provider](docs/cookbook.md).

## Providers

An organization can generate jobs from its own OCI image instead of copying
the same scripts into many repositories:

```sh
CICD_WORKSPACE="$PWD" \
SIMPICI_PROVIDERS='ghcr.io/acme/simpici-provider:1' \
  "$SIMPICI_TOOLS/bin/simpici-executor"
```

Replace the example image with your own provider. Set the same environment
variable when using the GitHub composite action; the reusable workflow exposes
it as the `provider` input.

The provider writes ordinary jobs to `$CICD_PROVIDER_OUT`. It receives a
read-only checkout and its own writable directory, but no registry credentials
or Docker socket. Merge precedence is:

1. Repository files win.
2. Earlier providers win over later providers.
3. A provider may add to the repository's CI, not replace existing files.

Separate multiple providers with whitespace. A failed provider fails
preparation. Providers must run even in plan-only mode so their jobs can
be discovered.

**Providers are trusted executable code**, not a safe plugin sandbox.
SimpiCI enforces neither organizational ownership nor digest pinning.
Use reviewed images, preferably pinned by digest, and update them deliberately.
A moving `:main` tag is not a pin.

An external example is the
[Getty Dist::Zilla bundle's provider](https://github.com/Getty/p5-dist-zilla-pluginbundle-author-getty/tree/main/simpici-provider).
That project documents its supported Perl versions and prerequisites;
SimpiCI itself has no Dist::Zilla-specific matrix.

## Native daemon

You do not need a hosted CI service. `simpicid` polls the refs you choose,
detects new revisions and builds them using the shared executor. For GitHub
push latency with a long safety interval, the separate
[`simpici-relay`](deploy/relay/README.md) verifies webhooks and wakes an internal
UDP listener; the daemon still trusts only its own Git poll.

From a SimpiCI checkout, with Perl and `cpanm` installed on the host:

```sh
cpanm --installdeps .
```

Create a configuration such as `simpici.json`:

```json
{
  "root": "./var",
  "interval": 60,
  "timeout": 900,
  "repositories": [
    {
      "name": "acme/example",
      "clone_url": "https://github.com/acme/example.git",
      "refs": ["refs/heads/main"],
      "build_initial": true
    }
  ]
}
```

Replace the name and clone URL with your repository. Its `.cicd` files must
already be committed. This example uses only settings supported today.

```sh
# Check the configuration: reads no remote and writes nothing.
perl -Ilib bin/simpicid --config simpici.json --check

# Poll once, including a build of the existing branch tip.
perl -Ilib bin/simpicid --config simpici.json --once

# Keep polling.
perl -Ilib bin/simpicid --config simpici.json
```

- `--check` makes the check the daemon makes when it starts and nothing
  else. It exits with 0 if the daemon would start with the file and with 1
  if not, and then prints everything that is wrong, one line each on
  standard error and without a value of the configuration. A key that
  nothing reads, such as a misspelt setting, gets a line that begins with
  `simpicid: warning:` and is no error. Run it before every restart, see the
  [operations guide](deploy/README.md#check-the-configuration-before-you-start-or-restart).

- `build_initial: false` records the existing state on the first poll without
  building it.
- `refs` is the **polling filter**, not global authorization for other entry
  points such as the one-shot CLI.
- `clone_url` is an `https://`, `http://`, `ssh://` or `file://` URL, an SSH
  address such as `git@host:path` or an absolute path, and contains no
  credentials. With anything else, such as `https://user:token@…`,
  `ssh://user:password@…`, a remote helper like `ext::…`, another scheme or
  a string that begins with `-`, `simpicid` exits at start and names the
  repository. Give credentials to git through a credential helper or an SSH
  key of the account that runs it. The forms, the reasons and what an
  upgrade can refuse are in the
  [operations guide](deploy/README.md#accepted-clone-urls).
- Every entry of `repositories` is an object with a `name` and a
  `clone_url`, the name without control characters such as a tab or a line
  end, and with `refs`, a list of ref names or patterns; `build_initial` is
  `true` or `false`. `simpicid` exits at start otherwise.
- `timeout` limits the native executor's runtime.
- `ls_remote_timeout` is a separate, optional limit for reading the refs of
  one repository; it defaults to 60 seconds.
- `interval`, `timeout` and `ls_remote_timeout` are positive integers of
  seconds. Anything else, a `mode` other than `local` or `dispatcher` and a
  configuration that is no JSON object keep `simpicid` from starting, with a
  message that names the setting and not its value.
- Polling remembers the last observed tip of each ref. In local mode, a change
  from `A → B → A` can build the same commit again; the dispatcher queue
  provides durable repository/ref/commit deduplication. A ref that disappears
  keeps its tip: back on the same commit it builds nothing, on another commit
  it is built. So does a ref that `refs` no longer selects: when the filter
  is widened again, it is built only if it has moved in between. The state
  never drops a ref by itself and is written only when it changes;
  [`simpici --state` and `--forget`](#recorded-tips) show it and take one ref
  out.
- Two `simpicid` on one `root`, such as a `--once` beside the running daemon,
  do not lose each other's tips: the second waits while the first polls a
  repository, a local build included, and builds nothing the first has built.
- `--once` ends a polling cycle. Its exit code does not replace the build
  status in the run report.
- A repository whose refs cannot be read, are not read within
  `ls_remote_timeout` or are more than 16 MiB of them is logged and skipped
  until the next cycle; the other repositories are still polled. `--once`
  then exits with 1. The line is one line of bounded length, with control
  characters of the remote's answer shown as `?`.
- `TERM`, `INT` and `HUP` end a query that waits for a remote, with the
  helpers git started for it, before they end the daemon.
  The same holds for a repository that returns no refs while configured refs
  of its last poll are missed. That line is a signal only: the recorded tips
  stay with or without it. A repository that has no refs at all at its first
  poll is skipped as well and gets no baseline, so `build_initial` decides
  once its refs are there. A mirror that is only partly synchronised is not
  recognised: let it finish before it is polled, see the
  [operations guide](deploy/README.md#2-polling-on-one-machine).

More templates: [local mode](etc/simpici.example.json) and
[dispatcher with secret grants](etc/simpici.dispatcher.example.json).
The local template builds SimpiCI itself. Its image build job needs an
image target such as `CICD_IMAGE_REPOSITORY=simpici-local` and skips itself
without one; for a local test where publishing is not wanted, also set
`CICD_PUBLISH_IMAGE=false`.
This is a convention of those repository scripts, not a security boundary.

### Build one commit

`simpici` expects a normalized event, not just a local path:

```sh
perl -Ilib bin/simpici --event event.json --root var
```

Required event fields are `source`, `event`, `repository`, `clone_url`, `ref`
and `commit`. The commit must be a full lowercase 40- or 64-character hex OID;
the ref must be canonical, such as `refs/heads/main`; the clone URL must be
one of the [accepted clone URLs](deploy/README.md#accepted-clone-urls), as
for a configured repository; `repository` and `event` are one line of text
without control characters, and `source` is `git-poll`, `webhook` or
`manual`.
The [operations guide](deploy/README.md) includes an example that generates
an event file.

The one-shot CLI is a trusted operator entry point. A run does not
read the daemon configuration or enforce its ref filters. It is not a
replacement for the dispatcher's queue/retry semantics either.

### Recorded tips

The same command shows what `simpicid` has recorded for the repositories of a
configuration, and takes one ref out of it. Neither reads a remote:

```sh
# One line per repository: recorded refs, how many the last poll did not see,
# the state file and its size.
perl -Ilib bin/simpici --config simpici.json --state

# The refs of one repository and their tips.
perl -Ilib bin/simpici --config simpici.json --state --repository acme/example

# Forget one ref of that repository.
perl -Ilib bin/simpici --config simpici.json --repository acme/example \
  --forget refs/heads/old-topic
```

- A repository is named as in the configuration, a ref by its full name; no
  file name has to be known.
- A forgotten ref that the repository no longer has is simply gone from the
  state. One it **still has is new at the next poll and is built**, whatever
  `build_initial` says; in dispatcher mode not if the queue already has that
  ref on that commit.
- `--forget` exits with 0 when the ref was forgotten, 1 when it was not
  recorded, 2 when the configuration has no such repository and 3 when the
  configuration or the state cannot be used.

Run it as the account of the daemon. Details are in the
[operations guide](deploy/README.md#the-recorded-tips-of-a-repository).

### Separate build VM and reports

For a separate build machine, `simpicid` uses `dispatcher` mode. The worker
retrieves jobs over a restricted outbound SSH connection.
[Keys, grants, mounts and recovery](deploy/README.md) belong in the operations
guide, not in build scripts.

`simpici-dispatch`, the endpoint behind that connection, gives a worker 30
seconds to send its request; the optional top-level setting
`request_read_timeout` of the dispatcher configuration changes that. Only
the reading is limited: a request that was read is served to its end,
however long the queue or the redaction of a large log take.

A request the dispatcher cannot serve tells the worker one line and no
more, `simpici-dispatch: <reason>` with one of `configuration unusable`,
`request not read in time`, `request too large`, `invalid request` and
`internal error`: the configuration names the repositories and secret files
of every project. What went wrong is written to `<root>/dispatch.log` on the
dispatcher, see
[when a request of a worker fails](deploy/README.md#when-a-request-of-a-worker-fails).

A secret grant that cannot be used keeps `simpicid` from starting in
dispatcher mode and fails every claim, and so does one that could never
apply to a run, such as a grant without `refs` or `events`. The message
names the repository and the secret, never the path of the secret file or
another value of the grant. `simpicid --check` lists every such grant.

The worker saves the completion of a run before it sends it, and sends it
again until the dispatcher answers. A dispatcher it cannot reach, or one that
fails, never ends that retry. A completion the dispatcher refuses for good,
because the lease of the run is over, the run is claimed under another worker
name or token, or the run is unknown, is moved to `<root>/rejected/<run>.json`
on the worker, named in one line on standard error, and the worker goes on
with the next claim. SimpiCI never removes those files; see
[a completion that cannot be delivered](deploy/README.md#a-completion-that-cannot-be-delivered).

The runner reports a run as `success`, `skipped`, `failed`, `timed_out` or
`signalled`; the dispatcher adds `interrupted` for a run whose lease expired.
`simpicid` in dispatcher mode marks such a run at the beginning of its next
polling cycle, whether or not a worker ever asks again, and logs
`simpicid: run <run> interrupted: its lease expired without a completion`;
a request of a worker does the same if it comes first. An interrupted run is
never run again by itself. That includes a claim that never reached its
worker because the dispatcher died between saving the lease and answering:
[recovery and limits](deploy/README.md#a-claim-that-never-reached-its-worker)
says how to recognise it and how to have the commit built after all.
A checkout command or an executor that a signal ended is `signalled` with the
exit code 128 plus the signal, never a success, and the checkout does not go
on after it.

A claim the worker cannot execute, such as an event it refuses or a secret
file it cannot write, is reported as `failed` with exit code `125`, and its
log ends with `SimpiCI::Worker run <run> aborted: <reason>`. The log is
published, so the reason is one of a fixed list and never the text of the
error: `invalid event in claim`, `invalid secrets in claim`,
`invalid secret name in claim`, `invalid secret value in claim`,
`invalid timeout in claim`, `cannot write secret files`,
`cannot create temporary directory`, `run supervisor failed` and, for
everything else, `internal error`. It names no path of the worker, no file
or line of its installation and no value of the claim. The error itself is
in the journal of the worker, in the same line; see
[recovery and limits](deploy/README.md#recovery-and-limits).

A run does not outlive whoever supervises it. `simpici-worker`, a local
`simpicid` and `simpici` end a run that is in progress when they receive
`TERM`, `INT` or `HUP`: the process group of the executor is ended, the job
containers of the run are killed and removed, and the run is reported as
`signalled`. If the supervisor is killed instead, a process it left beside
the executor does the same within seconds. Job containers carry the labels
`simpici.instance=<instance>` and `simpici.run=<instance>.<run>`, with a
random instance per state root, and only containers with the own label are
ever removed: not those of other workloads, and not those of a second worker
on the same Docker daemon. A worker also removes, at its start, the
containers of a run that was killed together with everything around it. See
[stopping a worker](deploy/README.md#stopping-a-worker-and-a-worker-that-is-killed).

Native runs write public report JSON and logs under `<root>/public/`.
**Local logs are not automatically redacted.** Review their contents before
publishing them. The lines SimpiCI itself adds to a log name neither the
state root nor the installation, and the checkout is made quietly; what git,
the container runtime and the jobs print is passed on as it is, the clone
URL in the output of `git fetch` included. Only the worker/dispatcher path
redacts secret values assigned by the dispatcher: every literal occurrence of
every value, also where two of them overlap. A `[REDACTED]` that is in the
text already counts as a marker, not as output: the dispatcher redacts what
the worker has redacted, and a value such as `RED` must not be found in the
worker's markers. A value that contains `[REDACTED]` is refused as a secret.
The dispatcher keeps the values of a claim in the clear under
`<root>/claims/` until the completion of the run is accepted, or until the
first polling cycle of `simpicid` after its lease expired, or a worker's
request if that comes first.
The worker keeps them under `<root>/secrets/` while the run lasts; a worker
that was killed removes what it left there at its next start.

The worker keeps no log either. What the jobs print is written unredacted
while the run lasts, redacted into the completion when it is over, and then
removed together with the checkout and the executor's temporary files, before
the completion is sent. Of a run, the worker keeps its small report JSON, and
a completion only until the dispatcher answered. What a killed worker left is
removed at its next start, and the first start of this version removes the
logs and checkouts that earlier versions kept. Output files that a job wrote
as another account than the worker may have to be removed by an operator.
[Where secret values are kept](deploy/README.md#where-secret-values-are-kept-and-for-how-long)
has the details.

The bundled `compose.yaml` is an **optional viewer example using a Podman
socket**, not a complete daemon stack. It requires, among other things,
`${XDG_RUNTIME_DIR}/podman/podman.sock`, suitable mounts and read access for
the web server. Once those are configured:

```sh
docker compose up -d
```

The viewer is then available at <http://127.0.0.1:8080/>. See the
[operations guide](deploy/README.md) for mounts, private file permissions and
alternatives. Hosted runs do not appear there automatically. Never publish
internal events, queue data, credentials or checkouts alongside reports.

## Forgejo and GitLab

**Forgejo Actions** can invoke the same composite action. A complete example
and runner requirements are in the [operations guide](deploy/README.md).
On a persistent self-hosted VM in particular, do not give untrusted PRs access
to Docker or production networks.

**GitLab repositories** can already be built by the native daemon using their
Git clone URL. This does not mean a dedicated GitLab hosted entry point or
automatic branch-protection queries are implemented. An accessible Git server
alone does not provide branch-protection metadata.

## Branch protection and policy

The following table describes the **agreed target semantics**, not current
runtime behavior:

| Metadata state | Intended default |
| --- | --- |
| No protected branches | Observed branches are treated equally; no mandatory policy. |
| Protected branches exist | Without an additional policy, only protected branches run. |
| Valid policy on the protected default branch | May admit additional branches. |
| Protection status unknown or query failed | No silent switch to unprotected mode. |

The repository-wide policy is to come from the default branch. When branch
protection is used, that branch must also be protected. Multiple protected
branches do not mean "the newest wins"; no `policy_branch` setting is planned.

Static branch metadata, forge adapters and a trusted JSON URL are proposed
alternative sources for the native daemon. The new settings are **not yet
available**. The [architecture decision](docs/superpowers/specs/2026-09-21-branch-policy-design.md)
distinguishes agreed decisions from proposed extensions.

## Development

```sh
prove -lr t/
```

Before a release, also run:

```sh
dzil test
```

`prove` is the normal development path; release tests require Dist::Zilla
and the distribution's dependencies. CLI help is available directly from
a checkout:

```sh
perl -Ilib bin/simpicid --help
perl -Ilib bin/simpici --help
perl -Ilib bin/simpici-relay --help
```

The internals are deliberately small: event normalization, filesystem store,
polling and runner, with an optional queue, dispatcher and worker. POD in
`lib/SimpiCI/` documents the Perl interfaces.

## Links and license

- [GitHub](https://github.com/Getty/simpici)
- [Forgejo](https://src.ci/cindustries/simpici)
- Container images: `raudssus/simpici` and `ghcr.io/getty/simpici`
- [Deployment](deploy/README.md) · [Cookbook](docs/cookbook.md)

Copyright 2026 Torsten Raudssus. SimpiCI is available under the same terms as
Perl itself. See [LICENSE](LICENSE).
