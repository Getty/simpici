#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use Carp qw( croak );
use JSON::MaybeXS;
use Path::Tiny qw( tempdir );
use SimpiCI::Event;
use SimpiCI::Runner;
use SimpiCI::Store;

{
  package Test::GitHubStatusHTTP;
  our ( @calls, @responses, $after_request );

  sub new {
    my ( $class, %arguments ) = @_;
    return bless { %arguments }, $class;
  }

  sub request {
    my ( $self, $method, $url, $options ) = @_;
    push @calls, {
      constructor => {
        timeout         => $self->{timeout},
        verify_SSL      => $self->{verify_SSL},
        default_headers => { $self->{default_headers}->%* },
      },
      method  => $method,
      url     => $url,
      options => { %$options },
    };
    my $response = @responses ? shift @responses
      : { status => 201, reason => 'Created', headers => {}, content => '{}' };
    $after_request->(scalar @calls) if $after_request;
    return $response;
  }

  package Test::GitHubStatusRunner;
  our @ISA = ('SimpiCI::Runner');
  sub github_status_http_class { 'Test::GitHubStatusHTTP' }
  sub github_status_retry_backoff { 0 }
}

package main;

# The checkout is local; github_status explicitly names the GitHub repository
# whose commit is being mirrored and tested.
my $fixture = tempdir;
for my $command (['init', '-q', '-b', 'main'], ['config', 'user.name', 'Test'],
    ['config', 'user.email', 'test@example.invalid']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git fixture failed';
}
$fixture->child('tracked')->spew_utf8('exact revision');
for my $command (['add', '.'], ['commit', '-qm', 'fixture']) {
  system('git', '-C', "$fixture", @$command) == 0 or croak 'git commit failed';
}
my $commit = `git -C $fixture rev-parse HEAD`;
chomp $commit;
my $event = SimpiCI::Event->new(
  source     => 'git-poll',
  event      => 'push',
  repository => 'owner/lab',
  clone_url  => "$fixture",
  ref        => 'refs/heads/main',
  commit     => $commit,
);

# A failed executor asks docker for containers. Tests never ask the host daemon.
my $tools = tempdir;
my $docker = $tools->child('docker');
$docker->spew_utf8("#!/bin/sh\nexit 0\n");
$docker->chmod(0755);
local $ENV{PATH} = $tools.':'.$ENV{PATH};

my $json = JSON::MaybeXS->new(canonical => 1);

sub status_setting {
  my ( $token, %override ) = @_;
  return {
    context    => 'ocp-lab',
    token_file => "$token",
    repository => 'other/project',
    %override,
  };
}

sub reset_http {
  my ( @responses ) = @_;
  @Test::GitHubStatusHTTP::calls = ();
  @Test::GitHubStatusHTTP::responses = @responses;
  undef $Test::GitHubStatusHTTP::after_request;
}

sub runner {
  my ( $root, $executor, $status, %override ) = @_;
  return Test::GitHubStatusRunner->new(
    store         => SimpiCI::Store->new(root => $root),
    timeout       => 30,
    runner_script => $executor,
    github_status => $status,
    %override,
  );
}

sub response {
  my ( $status, $content ) = @_;
  return { status => $status, reason => 'test response', headers => {}, content => $content // '{}' };
}

sub bodies {
  return [ map { $json->decode($_->{options}{content}) } @Test::GitHubStatusHTTP::calls ];
}

sub authorizations {
  return [ map { $_->{constructor}{default_headers}{authorization} } @Test::GitHubStatusHTTP::calls ];
}

sub status_log_lines {
  my ( $state ) = @_;
  return [ grep { /GitHub status post failed/ }
    $state->child('public/runs/1.log')->lines_utf8({ chomp => 1 }) ];
}

subtest 'pending and final success around the complete environment lifecycle' => sub {
  my $root = tempdir;
  my $token = $root->child('github-token');
  $token->spew_utf8("pending-token\n");
  my $executor_environment = $root->child('executor-environment');
  my $executor = $root->child('executor');
  $executor->spew_utf8("#!/bin/sh\nenv > '$executor_environment'\nexit 0\n");
  my $up = $root->child('up');
  $up->spew_utf8("#!/bin/sh\nexit 0\n");
  my $down = $root->child('down');
  $down->spew_utf8("#!/bin/sh\nprintf 'final-token\\n' > '$token'\nexit 0\n");
  $_->chmod(0755) for $executor, $up, $down;

  reset_http(response(201), response(201));
  my $state = $root->child('state');
  my $report = runner($state, $executor, status_setting($token,
    api_url => 'https://github.example/api/v3', target_url => 'https://ci.example/runs/{run}'),
    environment => { name => 'lab', up => [ "$up" ], down => [ "$down" ],
      phases => ['test'], down_timeout => 30 })->run($event);

  is [ $report->@{qw( state exit_code )} ], [ 'success', 0 ], 'the run succeeds';
  is scalar(@Test::GitHubStatusHTTP::calls), 2, 'one pending and one final status are posted';
  is [ map { $_->{method} } @Test::GitHubStatusHTTP::calls ], [qw( POST POST )],
    'both use POST';
  is [ map { $_->{url} } @Test::GitHubStatusHTTP::calls ], [
    'https://github.example/api/v3/repos/other/project/statuses/'.$commit,
    'https://github.example/api/v3/repos/other/project/statuses/'.$commit,
  ], 'the enterprise API endpoint names the configured repository and exact commit';
  is bodies(), [
    { state => 'pending', description => 'run 1 started', context => 'ocp-lab',
      target_url => 'https://ci.example/runs/1' },
    { state => 'success', description => 'run 1 succeeded', context => 'ocp-lab',
      target_url => 'https://ci.example/runs/1' },
  ], 'the pending and final payloads carry the run context and expanded target URL';
  is authorizations(), [ 'Bearer pending-token', 'Bearer final-token' ],
    'the final post rereads the token after environment down';
  is $Test::GitHubStatusHTTP::calls[0]{constructor}{verify_SSL}, 1,
    'the HTTP client verifies TLS certificates';
  is $Test::GitHubStatusHTTP::calls[0]{constructor}{default_headers}, {
    accept         => 'application/vnd.github+json',
    authorization  => 'Bearer pending-token',
    'content-type' => 'application/json',
  }, 'the request uses GitHub JSON and bearer authorization headers';

  my $public_report = $state->child('public/runs/1.json')->slurp_utf8;
  my $run_log = $state->child('public/runs/1.log')->slurp_utf8;
  my $executor_env = $executor_environment->slurp_utf8;
  unlike $public_report.$run_log.$executor_env, qr/pending-token|final-token/,
    'neither token reaches the report, log or executor environment';
  unlike $public_report.$run_log.$executor_env, qr/github-token|token_file|github_status/,
    'nor does the token setting or its private file name';
};

subtest 'a pending failure is logged once and never retried' => sub {
  my $root = tempdir;
  my $token = $root->child('private-token-file');
  $token->spew_utf8("pending-failure-token\n");
  my $executor = $root->child('executor');
  $executor->spew_utf8("#!/bin/sh\nexit 0\n");
  $executor->chmod(0755);
  reset_http(response(500, 'private response body'), response(201));

  my $state = $root->child('state');
  my $report = runner($state, $executor, status_setting($token))->run($event);
  is $report->{state}, 'success', 'the failed pending post does not change the run state';
  is scalar(@Test::GitHubStatusHTTP::calls), 2,
    'the pending post is attempted once and the final post still happens once';
  is $Test::GitHubStatusHTTP::calls[0]{url},
    'https://api.github.com/repos/other/project/statuses/'.$commit,
    'the public GitHub API is the default';
  is status_log_lines($state),
    ['SimpiCI::Runner GitHub status post failed: HTTP 500, context ocp-lab'],
    'the log line contains only the HTTP status and context';
  unlike $state->child('public/runs/1.log')->slurp_utf8,
    qr/pending-failure-token|private-token-file|private response body/,
    'without the token, its path or response body';
};

subtest 'a final status retries three times with a fresh token' => sub {
  my $root = tempdir;
  my $token = $root->child('github-token');
  $token->spew_utf8("token-1\n");
  my $executor = $root->child('executor');
  $executor->spew_utf8("#!/bin/sh\nexit 0\n");
  $executor->chmod(0755);
  reset_http(response(201), response(500), response(502), response(201));
  $Test::GitHubStatusHTTP::after_request = sub {
    my ( $number ) = @_;
    $token->spew_utf8('token-'.($number + 1)."\n") if $number < 4;
  };

  my $state = $root->child('state');
  my $report = runner($state, $executor, status_setting($token))->run($event);
  is $report->{state}, 'success', 'two failed final attempts do not change the run state';
  is scalar(@Test::GitHubStatusHTTP::calls), 4, 'pending plus three final attempts are made';
  is authorizations(), [ map { 'Bearer token-'.$_ } 1 .. 4 ],
    'every attempt reads the rotated token anew';
  is status_log_lines($state), [
    'SimpiCI::Runner GitHub status post failed: HTTP 500, context ocp-lab',
    'SimpiCI::Runner GitHub status post failed: HTTP 502, context ocp-lab',
  ], 'only failed attempts add their bounded log line';
};

subtest 'three failed final attempts are the limit' => sub {
  my $root = tempdir;
  my $token = $root->child('github-token');
  $token->spew_utf8("retry-limit-token\n");
  my $executor = $root->child('executor');
  $executor->spew_utf8("#!/bin/sh\nexit 0\n");
  $executor->chmod(0755);
  reset_http(response(201), response(500), response(501), response(503), response(201));

  my $state = $root->child('state');
  my $report = runner($state, $executor, status_setting($token))->run($event);
  is $report->{state}, 'success', 'exhausting final retries does not change the run state';
  is scalar(@Test::GitHubStatusHTTP::calls), 4, 'there is no fourth final attempt';
  is scalar(status_log_lines($state)->@*), 3,
    'each of the three failed final attempts gets one line';
};

subtest 'final run states map to GitHub states' => sub {
  my @cases = (
    [ skipped   => "#!/bin/sh\nexit 78\n", 'skipped', 78, 'success', 'skipped', 30 ],
    [ failed    => "#!/bin/sh\nexit 7\n", 'failed', 7, 'failure', 'run 1 failed', 30 ],
    [ timed_out => "#!/bin/sh\nsleep 60\n", 'timed_out', 124, 'error', 'run 1 timed out', 1 ],
    [ signalled => "#!/bin/sh\nkill -KILL \$\$\n", 'signalled', 137, 'error', 'run 1 signalled', 30 ],
  );
  for my $case (@cases) {
    my ( $label, $script, $run_state, $exit_code, $github_state, $description, $timeout ) = @$case;
    my $root = tempdir;
    my $token = $root->child('github-token');
    $token->spew_utf8("mapping-token\n");
    my $executor = $root->child('executor');
    $executor->spew_utf8($script);
    $executor->chmod(0755);
    reset_http(response(201), response(201));

    my $report = runner($root->child('state'), $executor, status_setting($token),
      timeout => $timeout)->run($event);
    is [ $report->@{qw( state exit_code )} ], [ $run_state, $exit_code ],
      $label.' is the native run result';
    is bodies()->[-1], {
      state       => $github_state,
      description => $description,
      context     => 'ocp-lab',
    }, 'and maps to the required final GitHub status';
  }
};

done_testing;
