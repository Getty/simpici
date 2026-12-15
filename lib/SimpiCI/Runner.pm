package SimpiCI::Runner;
our $VERSION = '0.001';

use Moo;

# ABSTRACT: Exact-checkout SimpiCI run supervisor

use SimpiCI::Config;
use SimpiCI::Event;
use SimpiCI::Store;
use Carp qw( croak );
use Fcntl qw( LOCK_EX LOCK_NB );
use File::Which qw( which );
use HTTP::Tiny;
use IO::Select;
use IO::Socket::SSL;
use JSON::MaybeXS;
use Net::SSLeay;
use Path::Tiny qw( path );
use POSIX qw( WNOHANG setpgid strftime );
use Scalar::Util qw( blessed );
use Time::HiRes qw( sleep time );
use Types::Standard qw( ArrayRef CodeRef HashRef Int InstanceOf Str );
use namespace::autoclean;

has store => (
  is       => 'ro',
  isa      => InstanceOf['SimpiCI::Store'],
  required => 1,
);

has timeout => (
  is      => 'ro',
  isa     => Int,
  default => sub { 3600 },
);

has runner_script => (
  is      => 'lazy',
  isa     => InstanceOf['Path::Tiny'],
  coerce  => 1
);

# Asked instead of a signal: a caller that holds the signals which end it
# back itself, because it has more to finish than the run, says here which
# one it received.
has stop_requested => (
  is        => 'ro',
  isa       => CodeRef,
  predicate => 1,
);

# The signal the runner itself took while it made a run. Written by its
# handler, and so not read-only.
has _stopped_by => (
  is       => 'rw',
  init_arg => undef,
);

# Settings of a repository for the executor. Without them the executor has
# its own defaults, and is not told of them at all.
has jobs_dir => (
  is        => 'ro',
  isa       => Str,
  predicate => 1,
);

has docker_phases => (
  is        => 'ro',
  isa       => ArrayRef[Str],
  predicate => 1,
);

has secret_phases => (
  is        => 'ro',
  isa       => ArrayRef[Str],
  predicate => 1,
);

# What is brought up on the host before the executor and taken down after
# it: name, up, down, phases and down_timeout.
has environment => (
  is        => 'ro',
  isa       => HashRef,
  predicate => 1,
);

# A local run may report its lifecycle to one GitHub commit-status context.
# The token stays in its file and is read for each request.
has github_status => (
  is        => 'ro',
  isa       => HashRef,
  predicate => 1,
);

# The name of an environment and the job directory become parts of paths.
# They are held to the rules of the configuration, and so is the rest of an
# environment.
sub BUILD {
  my ( $self ) = @_;

  my $rules = $self->config_class;
  croak __PACKAGE__.' invalid jobs_dir' if $self->has_jobs_dir && !$rules->jobs_dir_valid($self->jobs_dir);
  return unless $self->has_environment;
  my ( $rejection ) = $rules->repository_setting_rejections({ environment => $self->environment }, 'environment');
  croak __PACKAGE__.' '.$rejection if defined $rejection;
  croak __PACKAGE__.' environment needs a down_timeout'
    unless defined $self->environment->{down_timeout};
  return;
}

sub _build_runner_script {
  my ( $self ) = @_;

  my $repository_executor = path('bin/simpici-executor')->absolute;
  return $repository_executor if -x $repository_executor;
  my $installed_executor = which('simpici-executor');
  croak __PACKAGE__.' cannot find simpici-executor' unless $installed_executor;
  return path($installed_executor);
}

# The signals that end a supervisor in an orderly way. While a command of a
# run is executed, each of them ends the run first.
sub stop_signals { qw( TERM INT HUP ) }

# Those of them the process does not ignore. What its caller chose to
# ignore, as under nohup, ends no run either.
sub stop_signals_in_effect {
  my ( $self ) = @_;
  return grep { ( $SIG{$_} // '' ) ne 'IGNORE' } $self->stop_signals;
}

# How long a process group that was told to end has before it is killed: the
# time the executor has to remove the containers it started.
sub termination_grace { 5 }

# How long one docker command of the supervisor itself may take.
sub docker_timeout { 30 }

# The class of what is run. Its constructor is where a commit is held to be
# an object id and a clone URL to be one git reads as an address.
sub event_class { 'SimpiCI::Event' }

# The class with the rules of the settings of a repository.
sub config_class { 'SimpiCI::Config' }

sub github_status_http_class { 'HTTP::Tiny' }

sub github_status_retry_backoff { 0.1 }

# How often a run that waits for its environment looks again.
sub environment_wait { 0.2 }

sub run {
  my ( $self, $event, $assigned_run ) = @_;

  # Not left to the caller, and said without what was given: the commit and
  # the clone URL of whatever this is would go on the command line of git.
  croak __PACKAGE__.' event must be a '.$self->event_class
    unless blessed $event && $event->isa($self->event_class);
  croak __PACKAGE__.' invalid assigned run'
    if defined $assigned_run && $assigned_run !~ /\A[1-9][0-9]*\z/;
  $self->_stopped_by(undef);
  my ( $report, $failure ) = $self->has_stop_requested
    ? $self->_run($event, $assigned_run)
    : $self->_run_holding_signals($event, $assigned_run);
  # Passed on once the run is ended and reported, and with the handlers of
  # the caller in place again: the signal ends this process as it would have
  # without a run, unless the caller has something to finish first.
  $self->end_by($self->_stopped_by) if defined $self->_stopped_by;
  croak $failure if defined $failure;
  return $report;
}

# The signals are taken for the whole run, not only while a command is
# waited for: one that arrives between two commands ends the run as well.
sub _run_holding_signals {
  my ( $self, @arguments ) = @_;

  my @signals = $self->stop_signals_in_effect;
  local @SIG{@signals}
    = ( sub { $self->_stopped_by($_[0]) unless defined $self->_stopped_by } ) x @signals;
  return $self->_run(@arguments);
}

# The signal that ends the run, whoever received it.
sub _stop_signal {
  my ( $self ) = @_;
  return $self->has_stop_requested ? $self->stop_requested->() : $self->_stopped_by;
}

# Returns the report, and what could not be written of a run that was
# stopped: that is no reason not to pass the signal on.
sub _run {
  my ( $self, $event, $assigned_run ) = @_;

  $self->store->prepare;
  my $run = $assigned_run // $self->store->allocate_run;
  my $state_root = $self->store->root->absolute;
  my $workspace = $state_root->child('work', $run);
  my $log = $state_root->child('public', 'runs', $run.'.log');
  my $started = time;
  my $report = {
    run        => $run,
    state      => 'running',
    started_at => $self->_timestamp($started),
    log        => '/runs/'.$run.'.log',
    $event->as_hash->%*
  };
  delete $report->{payload};
  delete $report->{clone_url};
  $self->_publish($report);
  $self->_post_github_status($event, $run, $log, 'pending', 'run '.$run.' started', 1)
    if $self->has_github_status;

  $workspace->mkpath;
  my $git = sub {
    my ( $timeout, @arguments ) = @_;
    return $self->_execute(log => $log, timeout => $timeout, name => 'git',
      command => [ 'git', @arguments ]);
  };
  # Quietly: git would say where it made the repository, and the log of a
  # run is published.
  my $result = $git->(120, 'init', '--quiet', $workspace->stringify);
  # Neither the clone URL nor the commit of an event begins with "-": its
  # constructor refuses both. The "--" holds without that rule. It is what
  # every git takes for the end of the options of these two commands; at
  # fetch, the commit would otherwise name the program to run as upload-pack.
  $result = $git->(120, '-C', $workspace->stringify,
    'remote', 'add', '--', 'origin', $event->clone_url) if $result->{exit_code} == 0;
  $result = $git->(300, '-C', $workspace->stringify,
    'fetch', '--depth=1', '--', 'origin', $event->commit) if $result->{exit_code} == 0;
  # No "--" here: checkout would take the commit behind it for a path. The
  # "--end-of-options" that stands for it is known to git from 2.24 on and
  # works at checkout from 2.44 on, and is left out for every git before
  # that. Only what the fetch found at the remote gets here, and no option
  # of checkout runs a program.
  $result = $git->(120, '-C', $workspace->stringify,
    'checkout', '--detach', $event->commit) if $result->{exit_code} == 0;

  if ($result->{exit_code} == 0) {
    my $event_file = $self->store->write_json('runs/'.$run.'/event.json',
      $event->as_hash);
    my %environment = (
      CICD_RUN_NUMBER => $run,
      CICD_SOURCE     => $event->source,
      CICD_EVENT      => $event->event,
      CICD_REPOSITORY => $event->repository,
      CICD_CLONE_URL  => $event->clone_url,
      CICD_REF        => $event->ref,
      CICD_COMMIT     => $event->commit,
      CICD_WORKSPACE  => $workspace->stringify,
      CICD_EVENT_FILE => $event_file->stringify,
      CICD_ROOT       => $workspace->child($self->jobs_dir // '.cicd')->stringify,
      GITHUB_WORKSPACE => $workspace->stringify,
      SIMPICI_INSTANCE => $self->store->instance,
      $self->_executor_settings,
    );
    my $timeout = $self->timeout;
    my $held;
    if ($self->has_environment) {
      ( $held, $result ) = $self->_environment_up($run, $event, $log);
      # up and the executor share the limit of the run.
      $timeout = $held->{deadline} - time if $held && $held->{deadline};
    }
    if ($result->{exit_code} == 0 && $self->has_environment && $timeout <= 0) {
      $result = { exit_code => 124, timed_out => 1 };
    } elsif ($result->{exit_code} == 0) {
      # Written before the executor starts and removed once none of its
      # containers can be left: while it is there, some may be.
      my $containers = $self->_containers_file($run);
      $containers->parent->mkpath;
      $containers->spew_utf8($self->container_label($run)."\n");
      $result = $self->_execute(log => $log, timeout => $timeout, run => $run,
        environment => { %ENV, %environment }, directory => $workspace->stringify,
        name => 'the executor', command => [ $self->runner_script->stringify ]);
      $self->_settle_containers($run, $result);
    }
    # After every up that was started, whatever ended the run: a signal of
    # the supervisor is passed on once the environment is down.
    $self->_release_environment($held, $log);
  }
  my $finished = time;
  $report->{state} = $result->{timed_out} ? 'timed_out'
    : $result->{signal} ? 'signalled'
    : $result->{failed} ? 'failed'
    : $result->{exit_code} == 0 ? 'success'
    : $result->{exit_code} == 78 ? 'skipped' : 'failed';
  $report->{exit_code} = $result->{exit_code};
  $report->{signal} = $result->{signal} if $result->{signal};
  $report->{finished_at} = $self->_timestamp($finished);
  $report->{duration_seconds} = int($finished - $started);
  my $stopped = $result->{stopped};
  unless (defined $stopped) {
    $self->_publish($report);
    $self->_post_final_github_status($event, $report, $log) if $self->has_github_status;
    return { $report->%* };
  }
  my $reason = __PACKAGE__.' run '.$run.' stopped by signal '.$stopped."\n";
  warn $reason;
  my $failure;
  eval { $log->append_utf8($reason); $self->_publish($report); 1 }
    or $failure = __PACKAGE__.' cannot report run '.$run.': '.$self->_reason($@);
  warn $failure."\n" if defined $failure;
  $self->_post_final_github_status($event, $report, $log) if $self->has_github_status;
  return ( { $report->%* }, $failure );
}

sub _post_final_github_status {
  my ( $self, $event, $report, $log ) = @_;

  my %state = (
    success   => 'success',
    skipped   => 'success',
    failed    => 'failure',
    timed_out => 'error',
    signalled => 'error',
  );
  my %description = (
    success   => 'run '.$report->{run}.' succeeded',
    skipped   => 'skipped',
    failed    => 'run '.$report->{run}.' failed',
    timed_out => 'run '.$report->{run}.' timed out',
    signalled => 'run '.$report->{run}.' signalled',
  );
  return $self->_post_github_status($event, $report->{run}, $log,
    $state{ $report->{state} }, $description{ $report->{state} }, 3);
}

sub _post_github_status {
  my ( $self, $event, $run, $log, $state, $description, $attempts ) = @_;

  my $setting = $self->github_status;
  my $context = $setting->{context};
  my $repository = $self->config_class->github_repository($setting->{repository}, $event->clone_url);
  my $api_url = $setting->{api_url} // 'https://api.github.com';
  $api_url =~ s{/+\z}{};
  my $url = defined $repository
    ? $api_url.'/repos/'.$repository.'/statuses/'.$event->commit : undef;
  my $target_url = $setting->{target_url};
  $target_url =~ s/\{run\}/$run/g if defined $target_url;
  my $content = JSON::MaybeXS->new(canonical => 1)->encode({
    state       => $state,
    description => $description,
    context     => $context,
    defined $target_url ? ( target_url => $target_url ) : (),
  });

  for my $attempt (1 .. $attempts) {
    my $token = $self->config_class->github_status_token($setting->{token_file});
    my $response;
    if (defined $token && defined $url) {
      $response = eval {
        $self->github_status_http_class->new(
          timeout         => 10,
          verify_SSL      => 1,
          default_headers => {
            accept         => 'application/vnd.github+json',
            authorization  => 'Bearer '.$token,
            'content-type' => 'application/json',
          },
        )->request('POST', $url, { content => $content });
      };
    }
    my $status = ref $response eq 'HASH' && defined $response->{status}
      && !ref $response->{status} && $response->{status} =~ /\A[0-9]{3}\z/
      ? $response->{status} : 599;
    return 1 if $status == 201;
    eval { $log->append_utf8(__PACKAGE__.' GitHub status post failed: HTTP '.$status
      .', context '.$context."\n"); 1 };
    sleep $self->github_status_retry_backoff * $attempt if $attempt < $attempts;
  }
  return;
}

# The settings of the executor this runner was given, and only those.
sub _executor_settings {
  my ( $self ) = @_;

  my $environment = $self->environment;
  return (
    $self->has_jobs_dir ? ( SIMPICI_JOBS_DIR => $self->jobs_dir ) : (),
    $self->has_docker_phases ? ( SIMPICI_DOCKER_PHASES => join ' ', $self->docker_phases->@* ) : (),
    $self->has_secret_phases ? ( SIMPICI_SECRET_PHASES => join ' ', $self->secret_phases->@* ) : (),
    $environment ? (
      SIMPICI_ENVIRONMENT_DIR    => $self->environment_directory->stringify,
      SIMPICI_ENVIRONMENT_PHASES => join(' ', $environment->{phases}->@*),
    ) : (),
  );
}

#### Environment

# Below the state root and outside public/: the lock that is held from up to
# the end of down, the marker that names the run while the environment may
# be up, and the directory up hands to the jobs.
sub _environment_path {
  my ( $self, $suffix ) = @_;

  return $self->store->root->absolute->child('environments',
    $self->environment->{name}.( $suffix // '' ));
}

sub environment_directory { $_[0]->_environment_path }

sub _environment_lock { $_[0]->_environment_path('.lock') }

sub _environment_marker { $_[0]->_environment_path('.json') }

# The open lock, or nothing if another process holds it. Croaks if it cannot
# be asked.
sub _try_environment_lock {
  my ( $self ) = @_;

  my $file = $self->_environment_lock;
  $file->parent->mkpath;
  my $lock = $file->opena_raw;
  return $lock if flock($lock, LOCK_EX | LOCK_NB);
  croak __PACKAGE__.' cannot lock environment '.$self->environment->{name}.': '.$!
    unless $!{EWOULDBLOCK} || $!{EAGAIN} || $!{EINTR};
  return;
}

# What the marker says of the run that brought the environment up. A marker
# that cannot be read still marks the environment as up.
sub _marker_fields {
  my ( $self ) = @_;

  my $fields = eval { JSON::MaybeXS->new->decode($self->_environment_marker->slurp_utf8) };
  return {} unless ref $fields eq 'HASH';
  return { map { $_ => $fields->{$_} } grep { defined $fields->{$_} && !ref $fields->{$_} }
    qw( run repository ref commit ) };
}

# Brings the environment up for a run. Returns what is held, and the result
# of what was done: an exit code of 0 if up succeeded. What is held is
# released by _release_environment, which takes the environment down again
# if up was started.
sub _environment_up {
  my ( $self, $run, $event, $log ) = @_;

  my $name = $self->environment->{name};
  my $lock = $self->_try_environment_lock;
  unless ($lock) {
    $log->append_utf8(__PACKAGE__.' environment '.$name.' is in use by another run; waiting for it'."\n");
    until ($lock = $self->_try_environment_lock) {
      my $stop = $self->_stop_signal;
      return ( undef, $self->_stopped($stop) ) if defined $stop;
      sleep $self->environment_wait;
    }
  }
  my $held = { lock => $lock };
  # Its lock could be taken, so the run it names is over: it ended without
  # taking the environment down.
  if ($self->_environment_marker->is_file) {
    my $fields = $self->_marker_fields;
    my $failure = $self->_take_down($fields, $log);
    return ( $held, { exit_code => $failure->{exit_code}, failed => 1 } ) if $failure;
  }
  my $stop = $self->_stop_signal;
  return ( $held, $self->_stopped($stop) ) if defined $stop;
  my $directory = $self->environment_directory;
  $directory->remove_tree({ safe => 0 }) if -e $directory;
  $directory->mkpath;
  chmod 0700, $directory->stringify or croak __PACKAGE__.' cannot create '.$directory.': '.$!;
  my %fields = ( run => $run, repository => $event->repository, ref => $event->ref,
    commit => $event->commit );
  $self->store->write_json('environments/'.$name.'.json', { %fields,
    started_at => $self->_timestamp(time) });
  $held->{fields} = \%fields;
  $held->{deadline} = time + $self->timeout;
  my $result = $self->_execute(log => $log, timeout => $self->timeout,
    name => 'environment up', command => [ $self->environment->{up}->@* ],
    directory => $directory->stringify, environment => $self->_environment_variables(\%fields));
  return ( $held, $result ) if $result->{exit_code} == 0 || $result->{stopped};
  $log->append_utf8(__PACKAGE__.' environment '.$name.' up '.$self->_ending($result, $self->timeout)."\n");
  return ( $held, $result->{timed_out} || $result->{signal} ? $result : { %$result, failed => 1 } );
}

# Takes the environment down if up was started, and lets go of it.
sub _release_environment {
  my ( $self, $held, $log ) = @_;

  return unless $held;
  $self->_take_down($held->{fields}, $log, 1) if $held->{fields};
  close $held->{lock};
  return;
}

# Runs down for the run of the fields, and returns nothing if it succeeded.
# Then the directory and the marker are removed; otherwise both stay, and the
# result of down is returned.
sub _take_down {
  my ( $self, $fields, $log, $own ) = @_;

  my $name = $self->environment->{name};
  $log->append_utf8(__PACKAGE__.' environment '.$name.' was left up by run '
    .( $fields->{run} // '?' ).' and is taken down'."\n") unless $own;
  my $directory = $self->environment_directory;
  $directory->mkpath;
  my $limit = $self->environment->{down_timeout};
  my $result = $self->_execute(log => $log, timeout => $limit, unstoppable => 1,
    name => 'environment down', command => [ $self->environment->{down}->@* ],
    directory => $directory->stringify, environment => $self->_environment_variables($fields));
  unless ($result->{exit_code} == 0 && !$result->{signal}) {
    my $reason = 'environment '.$name.' down '.$self->_ending($result, $limit).'; it stays marked as up';
    $log->append_utf8(__PACKAGE__.' '.$reason."\n");
    warn __PACKAGE__.' '.$reason."\n";
    return $result;
  }
  $directory->remove_tree({ safe => 0 });
  $self->_environment_marker->remove;
  return;
}

# The environment of up and down: that of the supervisor, the run they are
# for, and where up hands over to the jobs.
sub _environment_variables {
  my ( $self, $fields ) = @_;

  return {
    %ENV,
    ( map { defined $fields->{$_} ? ( 'CICD_'.uc($_) => $fields->{$_} ) : () }
      qw( repository ref commit ) ),
    defined $fields->{run} ? ( CICD_RUN_NUMBER => $fields->{run} ) : (),
    SIMPICI_ENVIRONMENT_DIR => $self->environment_directory->stringify,
  };
}

# How a command ended that did not succeed, in words.
sub _ending {
  my ( $self, $result, $limit ) = @_;

  return $result->{timed_out} ? 'was not over within '.$limit.' s'
    : $result->{signal} ? 'was ended by signal '.$result->{signal}
    : 'exited with '.$result->{exit_code};
}

sub take_down_stale_environment {
  my ( $self ) = @_;

  croak __PACKAGE__.' has no environment' unless $self->has_environment;
  return unless $self->_environment_marker->is_file;
  # Held by a run that is still going: nothing is stale.
  my $lock = $self->_try_environment_lock // return;
  my $failure;
  if ($self->_environment_marker->is_file) {
    my $fields = $self->_marker_fields;
    my $run = $fields->{run} // '';
    # Down is written to the log of the run that brought the environment up.
    my $log = $run =~ /\A[1-9][0-9]*\z/
      ? $self->store->root->absolute->child('public', 'runs', $run.'.log')
      : $self->_environment_path('.log');
    $log->parent->mkpath;
    $failure = $self->_take_down($fields, $log);
  }
  close $lock;
  return $failure;
}

sub end_by {
  my ( $self, $signal ) = @_;

  croak __PACKAGE__.' invalid signal' unless grep { $_ eq ( $signal // '' ) } $self->stop_signals;
  kill $signal, $$;
  # Still here. With a handler in place, the caller decides what follows.
  # Without one the signal was spared this process, as the first process of
  # a container is spared its own: it ends all the same, with the exit code
  # a shell gives the signal.
  my $handler = $SIG{$signal};
  return if ref $handler || ( defined $handler && length $handler && $handler ne 'DEFAULT' );
  exit 128 + $self->_signal_number($signal);
}

sub _signal_number {
  my ( $self, $signal ) = @_;
  return POSIX->can('SIG'.$signal)->();
}

sub _publish {
  my ( $self, $report ) = @_;

  $self->store->write_json('public/runs/'.$report->{run}.'.json', $report);
  $self->store->write_json('public/runs/index.json', {
    latest => $report->{run},
    runs   => [ $report->{run} ]
  });
}

sub _execute {
  my ( $self, %arg ) = @_;

  my @command = $arg{command}->@*;
  # A run that was told to end starts no further command, except the one
  # that is to be made however it ended: that one ends by its limit alone.
  my $stop = $arg{unstoppable} ? undef : $self->_stop_signal;
  return $self->_stopped($stop) if defined $stop;
  # The writing end of the first pipe is held by this process alone. Its end
  # closes the pipe, whatever ended it, and that is how the watcher in the
  # group of the command learns of it. The second pipe holds the command
  # back until the watcher is there.
  pipe(my $watched, my $alive) or croak __PACKAGE__.'->_execute cannot create a pipe: '.$!;
  pipe(my $gate, my $go) or croak __PACKAGE__.'->_execute cannot create a pipe: '.$!;
  my $pid = fork;
  croak __PACKAGE__.'->_execute cannot fork: '.$! unless defined $pid;
  unless ($pid) {
    # Not the handlers of the supervisor: a signal for the group that
    # arrives before the command is one must end this process, not be noted.
    $SIG{$_} = 'DEFAULT' for grep { ref $SIG{$_} } $self->stop_signals;
    setpgid(0, 0);
    close $_ for $watched, $alive, $go;
    # Without a supervisor to say so, the command is not started at all.
    my ( $read, $byte );
    do { $read = sysread $gate, $byte, 1 } while !defined $read && $!{EINTR};
    POSIX::_exit(126) unless $read;
    close $gate;
    chdir $arg{directory} if defined $arg{directory};
    %ENV = $arg{environment}->%* if defined $arg{environment};
    # Kept for a command that cannot be started, if there is one to keep. A
    # command that can be started closes it: Perl opens it to be closed on
    # exec.
    my $operator;
    open $operator, '>&', \*STDERR or undef $operator;
    open STDOUT, '>>', $arg{log} or POSIX::_exit(126);
    open STDERR, '>&', STDOUT or POSIX::_exit(126);
    # Not the warning of Perl, which would go to the log and name the
    # command and this file: the log is published and gets what was to be
    # started, standard error of the supervisor gets the command.
    { no warnings 'exec'; exec { $command[0] } @command; }
    my $reason = $!;
    syswrite STDERR, __PACKAGE__.' cannot start '.( $arg{name} // 'a command' ).': '.$reason."\n";
    syswrite $operator, __PACKAGE__.' cannot start '.$command[0].': '.$reason."\n" if $operator;
    POSIX::_exit(126);
  }
  # From this side as well: the watcher joins the group, and a signal for
  # the group must not arrive before there is one.
  setpgid($pid, $pid);
  my $watcher = fork;
  unless (defined $watcher) {
    my $reason = $!;
    kill 'KILL', $pid;
    waitpid($pid, 0);
    croak __PACKAGE__.'->_execute cannot fork: '.$reason;
  }
  $self->_watch_supervisor($watched, $pid, $arg{run}, $alive, $gate, $go) unless $watcher;
  close $_ for $watched, $gate;
  local $SIG{PIPE} = 'IGNORE';
  syswrite $go, '.';
  close $go;
  my $deadline = time + $arg{timeout};
  my ( $waited, $ended_for );
  while (($waited = waitpid($pid, WNOHANG)) == 0) {
    $stop = $arg{unstoppable} ? undef : $self->_stop_signal;
    if (defined $stop || time >= $deadline) {
      $ended_for = $stop // 'timeout';
      $self->_terminate($pid);
      last;
    }
    sleep 0.05;
  }
  my $status = $?;
  # The command is over. Said to the watcher, which would take a pipe that
  # only closes for the end of the supervisor; it may be gone already. It
  # is a child of this process and is waited for like the command.
  syswrite $alive, '.';
  close $alive;
  waitpid($watcher, 0);
  # Whatever the command left running in its group does not outlive it.
  kill 'KILL', -$pid;
  return { exit_code => 124, timed_out => 1 } if ( $ended_for // '' ) eq 'timeout';
  return $self->_stopped($ended_for) if defined $ended_for;
  # No status at all, as under an ignored SIGCHLD: how the command ended is
  # not known, and what is not known is not a result.
  croak __PACKAGE__.'->_execute lost '.$command[0].': '.$! if $waited < 0;
  # A command that a signal ended has no exit code, and the 0 in its place
  # would read as success. It gets the one a shell reports for it.
  my $signal = $status & 127;
  return { exit_code => $signal ? 128 + $signal : $status >> 8, signal => $signal };
}

# The result of a command that was ended, or not started, because the
# supervisor was told to end.
sub _stopped {
  my ( $self, $signal ) = @_;
  my $number = $self->_signal_number($signal);
  return { exit_code => 128 + $number, signal => $number, stopped => $signal };
}

# TERM for the whole group, so that the executor can remove the containers
# it started, then KILL for whatever of the group is left by then: a command
# that did not end, what it left running, and the watcher.
sub _terminate {
  my ( $self, $pid ) = @_;

  kill 'TERM', -$pid;
  my $deadline = time + $self->termination_grace;
  my $reaped;
  until ($reaped = waitpid($pid, WNOHANG)) {
    last if time >= $deadline;
    sleep 0.05;
  }
  kill 'KILL', -$pid;
  waitpid($pid, 0) unless $reaped;
  return;
}

# Never returns: this is the watcher, a child of the supervisor in the
# group of the command. It waits for the supervisor to end. A supervisor
# that is killed cannot end the command, and a command in a group of its
# own does not end because its supervisor did: the watcher then does what
# the supervisor would have done.
sub _watch_supervisor {
  my ( $self, $watched, $leader, $run, @others ) = @_;

  $SIG{$_} = 'IGNORE' for $self->stop_signals;
  # Its own copy of the writing end would keep the pipe open for ever.
  close $_ for @others;
  setpgid(0, $leader);
  my ( $read, $byte );
  do { $read = sysread $watched, $byte, 1 } while !defined $read && $!{EINTR};
  # A byte says that the command is over, the end of the pipe that the
  # supervisor is.
  POSIX::_exit(0) if $read;
  kill 'TERM', -$leader;
  my $deadline = time + $self->termination_grace;
  sleep 0.05 while kill(0, $leader) && time < $deadline;
  # The watcher leaves the group before it kills the rest of it: the
  # containers are removed once nothing is left that starts another.
  setpgid(0, 0);
  kill 'KILL', -$leader;
  POSIX::_exit(0) unless defined $run;
  eval {
    $self->remove_containers($run);
    $self->_containers_file($run)->remove;
    1;
  } or print STDERR __PACKAGE__.' cannot remove the containers of run '.$run.': '
    .$self->_reason($@)."\n";
  POSIX::_exit(0);
}

sub _containers_file {
  my ( $self, $run ) = @_;
  return $self->store->root->absolute->child('containers', $run);
}

# Only an executor that ended with 0 has seen every job it started end. One
# that was ended, or gave up, may have left containers it did not get to.
sub _settle_containers {
  my ( $self, $run, $result ) = @_;

  if ($result->{timed_out} || $result->{signal} || $result->{exit_code} != 0) {
    my $removed;
    unless (eval { $removed = $self->remove_containers($run); 1 }) {
      warn __PACKAGE__.' cannot remove the containers of run '.$run.': '.$self->_reason($@)."\n";
      return;
    }
    warn __PACKAGE__.' removed containers of run '.$run.': '.$removed."\n" if $removed;
  }
  $self->_containers_file($run)->remove;
  return;
}

# What an error says, without where it was raised.
sub _reason {
  my ( $self, $error ) = @_;
  my $reason = (split /\n/, $error // '')[0] // 'unknown error';
  $reason =~ s/\A(.*) at .+? line \d+\.?\z/$1/;
  return $reason;
}

sub container_label {
  my ( $self, $run ) = @_;

  return 'simpici.instance='.$self->store->instance unless defined $run;
  croak __PACKAGE__.' invalid run' unless $run =~ /\A[1-9][0-9]*\z/;
  return 'simpici.run='.$self->store->instance.'.'.$run;
}

sub remove_containers {
  my ( $self, $run ) = @_;

  my $label = $self->container_label($run);
  # The executor finds docker in the same way: where there is none, it
  # started no container.
  return 0 unless which('docker');
  my @containers = $self->_containers($label);
  return 0 unless @containers;
  # Killed first: not every daemon kills at once what it is told to remove,
  # and a job has no claim to the seconds it would be given to stop. How
  # the two commands ended is not asked, and what they say is not passed on:
  # a container that ended by itself in between is no error. What counts is
  # what is left.
  $self->_docker_quietly('kill', @containers);
  $self->_docker_quietly('rm', '-f', @containers);
  # A daemon that removes a killed container by itself may list it a moment
  # longer and refuse to remove it twice.
  my $deadline = time + $self->termination_grace;
  my @left;
  while (@left = $self->_containers($label)) {
    last if time >= $deadline;
    sleep 0.2;
  }
  croak __PACKAGE__.' containers left with the label '.$label.': '.scalar @left if @left;
  return scalar @containers;
}

# A file below containers/ names a run whose containers nobody removed: its
# supervisor ended with all of its group, or docker could not be asked.
sub remove_orphaned_containers {
  my ( $self ) = @_;

  my $directory = $self->store->root->absolute->child('containers');
  return 0 unless $directory->is_dir;
  my @files = $directory->children or return 0;
  my $removed = $self->remove_containers;
  $_->remove for @files;
  return $removed;
}

# Only ever with a label of this store, and only what looks like the id of
# a container: nothing else is passed on to docker rm.
sub _containers {
  my ( $self, $label ) = @_;

  # A filter without a value would name the containers of every store.
  croak __PACKAGE__.' cannot list containers: invalid label'
    unless $label =~ /\Asimpici\.(?:instance|run)=[0-9a-f]{32}(?:\.[1-9][0-9]*)?\z/;
  my $answer = $self->_docker('ps', '-aq', '--no-trunc', '--filter', 'label='.$label);
  croak __PACKAGE__.' cannot list containers: docker ps '.$answer->{error}
    if defined $answer->{error};
  my @containers = split /\n/, $answer->{output};
  croak __PACKAGE__.' cannot list containers: unexpected answer of docker ps'
    if grep { !/\A[0-9a-f]{12,64}\z/ } @containers;
  return @containers;
}

sub _docker_quietly {
  my ( $self, @arguments ) = @_;
  return $self->_docker(@arguments, { quiet => 1 });
}

sub _docker {
  my ( $self, @arguments ) = @_;

  my $option = ref $arguments[-1] eq 'HASH' ? pop @arguments : {};
  pipe(my $reader, my $writer) or croak __PACKAGE__.' cannot create a pipe: '.$!;
  my $pid = fork;
  croak __PACKAGE__.' cannot fork: '.$! unless defined $pid;
  unless ($pid) {
    setpgid(0, 0);
    open STDIN, '<', '/dev/null' or POSIX::_exit(126);
    open STDOUT, '>&', $writer or POSIX::_exit(126);
    if ($option->{quiet}) { open STDERR, '>', '/dev/null' or POSIX::_exit(126) }
    { no warnings 'exec'; exec { 'docker' } 'docker', @arguments; }
    POSIX::_exit(127);
  }
  close $writer;
  my $limit = $self->docker_timeout;
  my $deadline = time + $limit;
  my $open = IO::Select->new($reader);
  my $output = '';
  my $drain = sub {
    my ( $wait ) = @_;
    return 0 unless $open->count && $open->can_read($wait);
    my $read = sysread $reader, $output, 65536, length $output;
    $open->remove($reader) unless $read || ( !defined $read && $!{EINTR} );
    return 1;
  };
  my $waited;
  until ($waited = waitpid($pid, WNOHANG)) {
    if (time >= $deadline) {
      kill 'KILL', -$pid;
      waitpid($pid, 0);
      return { output => $output, error => 'not over within '.$limit.' s' };
    }
    $drain->(0.05) or $open->count or sleep 0.05;
  }
  my $status = $?;
  1 while $drain->(0);
  return { output => $output, error => 'ended in a way that cannot be read' } if $waited < 0;
  return { output => $output, error => 'ended by signal '.( $status & 127 ) } if $status & 127;
  return { output => $output, error => 'ended with '.( $status >> 8 ) } if $status >> 8;
  return { output => $output };
}

sub _timestamp {
  my ( $self, $epoch ) = @_;
  return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($epoch));
}

1;

=head1 NAME

SimpiCI::Runner - exact-checkout SimpiCI run supervisor

=head1 SYNOPSIS

  use Path::Tiny qw( path );

  my $runner = SimpiCI::Runner->new(
    store         => $store,
    timeout       => 3600,
    runner_script => path('/opt/simpici/bin/simpici-executor')
  );
  my $report = $runner->run($event);

=head1 DESCRIPTION

Makes one run: an exact detached checkout, then the shared executor, with a
published report at the beginning and at the end. Whatever ends a run before
its executor is over also ends the process group of the executor and
removes the containers it started; that is what L</Ending a run> and
L</Containers of a run> describe. The methods follow them.

=head2 The log of a run

C<public/runs/E<lt>runE<gt>.log> below the store root is what the commands
of a run printed, standard output and standard error together and
unfiltered. It is published: by a local C<simpicid> as it stands, by a
worker through its dispatcher. The runner adds lines of its own to it: that
a run was stopped and that a command could not be started, see L</run> and
L</Ending a run>, and what became of an environment, see L</Environments>.
None names the store root, a file of the
installation or a line of one, and the checkout is initialised quietly for
the same reason: git would say where it made the repository.

What git and the executor print otherwise is not looked at. git names the
clone URL of the event when it fetches, and an error of a tool or of a job
may name a path of the host.

=head2 Ending a run

Each command of a run is started in a process group of its own. Once a
command is over, whatever it left running in that group is killed. A run is
ended before its command is over in three cases, and in each of them the
group is sent C<TERM>, has L</termination_grace> seconds to end, and is sent
C<KILL> with whatever of it is left by then. The executor answers C<TERM> by
killing and removing the containers it started; the grace is the time it has
for that.

=over 4

=item *

The command is not over within its limit.

=item *

The process that called C<run> receives one of L</stop_signals>. C<run>
takes these signals for as long as it lasts, between two commands as well
as during one. The command that is executed is ended and no further one is
started, a line

  SimpiCI::Runner run N stopped by signal TERM

is appended to the log of the run and warned, the report is published as
C<signalled>, and then the signal is passed on with L</end_by>, now with
whatever the caller had in place for it. Without a handler of the caller
that ends the process as the signal would have without a run. The signal is
passed on also if the line or the report could not be written; that is
warned as C<cannot report run N> with the reason, and croaked for a caller
that is still there. A run whose last command ended by itself before the
signal was noticed keeps its result, and the signal is passed on after it.

A signal the process ignores when C<run> is called, as C<HUP> under
C<nohup>, is left ignored and ends nothing, see L</stop_signals_in_effect>.

A caller that has more to finish than the run holds the signals back itself
and tells the runner where to ask, see L</stop_requested>: C<run> then takes
no signal and passes none on, and ends the run as soon as the caller says
that one arrived. L<SimpiCI::Worker> does that.

=item *

The process that called C<run> ends without having ended the command, as
when it is killed with C<KILL>. For every command, C<run> starts a second
process in the group of the command, which waits for exactly that and then
ends the group in the same way and removes the containers of the run. The
command is not started before that process is there. It holds what the
supervisor had open, a lock on the store included, until it is done. Nobody
is left to publish a result: the report stays at C<running>. If that
process is killed as well, as when a service manager kills everything of a
unit at once, the containers stay until L</remove_orphaned_containers> is
called.

=back

Nothing of this reaches a process that left the group of its command, or a
container that a job itself started through a Docker socket it was given.

=head2 Containers of a run

The executor is told the L<SimpiCI::Store/instance> of the store as
C<SIMPICI_INSTANCE> and labels every container it starts with
C<simpici.instance=INSTANCE> and C<simpici.run=INSTANCE.RUN>. While the
executor of a run is executed, the file C<containers/E<lt>runE<gt>> below
the store root holds the second of these labels.

An executor that ends with 0 has seen every job it started end, and the
file is removed with no question asked of docker. For every other end, an
exit code but 0 as well as a signal, the limit and a stop, the executor may
have given up with jobs still running, and L</remove_containers> is called
for the run. What it removed is warned as

  SimpiCI::Runner removed containers of run N: COUNT

and the file is removed. If it fails, the result of the run stands, the
reason is warned as

  SimpiCI::Runner cannot remove the containers of run N: REASON

and the file stays: it names a run whose containers may still be there.
C<run> never looks for the files of other runs; L<SimpiCI::Worker> does
before each claim.

=head2 Environments

A runner with an L</environment> brings it up on the host before the
executor of a run and takes it down after it, whatever ended the run. The
files of an environment are below the store root, outside F<public/>:

  environments/NAME.lock   held from before up to the end of down
  environments/NAME.json   the marker: the run that brought it up
  environments/NAME/       the handover directory, mode 0700

=over 4

=item *

The lock is taken first. Held by another run, of this runner or of another
one with an environment of the same name, the run waits for it, with the line

  SimpiCI::Runner environment NAME is in use by another run; waiting for it

in its log. A stop signal ends the wait, and the run is C<signalled>. The
time it waited does not count against L</timeout>.

=item *

A marker that is there although the lock could be taken names a run that
ended without taking the environment down. C<down> is run for it first, with
the line

  SimpiCI::Runner environment NAME was left up by run N and is taken down

If that C<down> fails, the run is C<failed> with its exit code, and neither
C<up> nor the executor is started.

=item *

Then the handover directory is made anew and empty, the marker is written
and C<up> is started in that directory, with the environment of the
supervisor and C<CICD_REPOSITORY>, C<CICD_REF>, C<CICD_COMMIT>,
C<CICD_RUN_NUMBER> and C<SIMPICI_ENVIRONMENT_DIR>, the path of the handover
directory. Its output goes to the log of the run. C<up> and the executor
share L</timeout>: the executor gets what C<up> left of it. An C<up> that
exits with anything but 0 is the state C<failed> with its exit code, 78
included; one that is not over within the limit is C<timed_out>. In either
case the executor is not started.

=item *

The executor is told the handover directory as C<SIMPICI_ENVIRONMENT_DIR>
and the phases of the environment as C<SIMPICI_ENVIRONMENT_PHASES>; the jobs
of those phases see the directory read-only under F</environment>.

=item *

After every C<up> that was started, C<down> runs with the same environment,
however the run ended: after a failing or timed-out C<up> or executor and
after a stop signal as well. A stop signal does not end C<down>; only its
C<down_timeout> does, and the signal is passed on after it. A C<down> that
succeeds removes the handover directory and the marker. One that does not is
logged and warned as

  SimpiCI::Runner environment NAME down exited with 1; it stays marked as up

and the marker stays, so the next run of the environment, or
L</take_down_stale_environment>, runs C<down> again. The run keeps the result
of its jobs.

=back

A supervisor that is killed with C<KILL> takes nothing down; its marker
stays for the next run. C<up> and C<down> should therefore be safe to run
again, and C<down> safe to run for an environment that is partly up or not
at all.

=head2 GitHub commit status

A runner with L</github_status> posts C<pending> after its initial running
report, and a final status after the run and its optional environment down
have ended. C<success> maps to C<success>, C<skipped> to C<success> with the
description C<skipped>, C<failed> to C<failure>, and C<timed_out> and
C<signalled> to C<error>.

Each request reads the token file anew. Pending is attempted once; a final
status is attempted up to three times with a short backoff. A failed request
does not change the report and appends one line that names only its HTTP
status and configured context, never the token, token file or response body.
There is no durable status outbox.

=head1 ATTRIBUTES

=head2 store

The L<SimpiCI::Store> of the runs. Required.

=head2 timeout

The seconds the executor of a run may take, together with C<up> of an
L</environment>. Defaults to 3600.

=head2 runner_script

The executor. Defaults to C<bin/simpici-executor> below the current
directory, or else to the C<simpici-executor> found in C<PATH>.

Besides what F<bin/simpici-executor> reads, the program is given
C<CICD_EVENT_FILE>, the F<event.json> of the run in the store, and
C<CICD_ROOT>, the job directory of the checkout. F<bin/simpici-executor>
reads neither: it writes an event file of its own and gives its jobs the
paths of their containers under these names. Both are there for a program
in its place.

=head2 jobs_dir

The directory of the checkout the jobs come from, told to the executor as
C<SIMPICI_JOBS_DIR>, and to a program in its place also in C<CICD_ROOT>, see
L</runner_script>. Without it the executor takes
F<.cicd>. Held to L<SimpiCI::Config/jobs_dir_valid>.

=head2 docker_phases

A list of phases, told to the executor as C<SIMPICI_DOCKER_PHASES>: those
that get the container engine socket. Without it the executor has its
default.

=head2 secret_phases

A list of phases, told to the executor as C<SIMPICI_SECRET_PHASES>: those
that get the secret file of their phase. Without it the executor has its
default.

=head2 environment

  environment => { name => 'ocp', up => ['/usr/local/libexec/ocp-up'],
    down => ['/usr/local/libexec/ocp-down'], phases => ['test'], down_timeout => 900 }

What is brought up for each run, see L</Environments>. Held to
L<SimpiCI::Config/repository_setting_rejections>; C<down_timeout> is
required here, the daemon puts in its default.

=head2 github_status

  github_status => { context => 'ocp-lab', token_file => '/run/secrets/github-status',
    repository => 'owner/project', target_url => 'https://ci.example/runs/{run}' }

The local GitHub status setting validated by L<SimpiCI::App::Eventd>. The
runner does not put it or its token into the executor environment. See
L</GitHub commit status>.

=head2 stop_requested

  my $stopped;
  local $SIG{TERM} = sub { $stopped //= $_[0] };
  my $runner = SimpiCI::Runner->new(store => $store, stop_requested => sub { $stopped });

A code reference that returns one of L</stop_signals> once the caller
received it, and nothing before. With it, C<run> installs no handlers of its
own, asks before each command and about every 50 milliseconds during one,
ends the run when it gets a signal and leaves ending the process to the
caller. For a caller that holds the signals back because it has more to put
away than the run.

=head1 METHODS

=head2 run

  my $report = $runner->run($event);
  my $report = $runner->run($event, $assigned_run);

Allocates a run, checks out the event's exact commit detached, invokes the
shared container executor, writes public report JSON excluding C<payload> and
C<clone_url>, captures unfiltered logs, and returns a report hash.

The event is an object of L</event_class>, a L<SimpiCI::Event> or one of a
subclass. For anything else, the fields of an event as a hash or an object
of another class with the same methods included, C<run> croaks with

  SimpiCI::Runner event must be a SimpiCI::Event

before it allocates a run or writes anything, and without repeating what it
was given. The clone URL and the commit of the event go on the command line
of git, and it is the constructor of that class that holds the commit to be
an object id and the clone URL to be one of L<SimpiCI::Event/CLONE URLS>;
the runner does not rely on its caller for that.

The checkout is four git commands: C<init>, C<remote add>, C<fetch> and
C<checkout>. C<remote add> and C<fetch> are given C<--> ahead of the remote,
the clone URL and the commit, so that git reads none of them as an option
even if it began with C<->; at C<fetch>, the commit would otherwise name
the program git runs as upload-pack. Every git takes C<--> for that.
C<checkout --detach> gets the commit as it is: behind C<--> it would be a
path, and the C<--end-of-options> that stands for it is known to git only
from 2.24 on, and at C<checkout> from 2.44 on. Only a commit the fetch found
at the remote gets that far.

Each command starts only after the one before it exited with 0, and the
executor only after all four did. The first command that ends in another way
ends the run, and how it ended is the result of the run:

=over 4

=item *

An exit code is the C<exit_code> of the report. From the executor, 0 is the
state C<success> and 78 is C<skipped>; every other exit code, and every exit
code but 0 of a git command, is C<failed>.

=item *

A command that cannot be started, because there is no C<git> in C<PATH> or
the executor is no file that can be executed, counts as one that exited
with 126, and so as C<failed>. The log gets one line for it, with the reason
the system gave,

  SimpiCI::Runner cannot start the executor: No such file or directory

or C<cannot start git>. Standard error of the supervisor gets the same line
with the path of the command in the place of C<the executor>, which the log
does not name.

=item *

A command that a signal ended is the state C<signalled>, with the number of
the signal as C<signal> and 128 plus that number as C<exit_code>, which is
what a shell reports for it. It never counts as an exit code of 0.

=item *

A command that is not over within its limit is ended with its process group
and is the state C<timed_out> with C<exit_code> 124. The limit is C<timeout>
for the executor, 300 seconds for C<fetch> and 120 for the other git
commands.

=item *

A command that is ended, or not started any more, because the supervisor
was told to end, see L</Ending a run>, is the state C<signalled> with the
signal the supervisor received: C<signal> 15 and C<exit_code> 143 for
C<TERM>.

=back

Croaks with C<lost> and the command if the way a command ended cannot be
read, as in a process that ignores C<SIGCHLD>: the report then stays at
C<running>, because there is no result to publish.

=head2 take_down_stale_environment

  my $failure = $runner->take_down_stale_environment;

Runs C<down> for an environment that a run left marked as up, if no run
holds its lock, as the next run would before its C<up>. Its output is
appended to the log of the run the marker names. Returns nothing if there
was nothing to take down or C<down> succeeded, and the result of C<down>
otherwise; the marker then stays. Croaks for a runner without an
L</environment>.

=head2 environment_directory

Returns the handover directory of the L</environment>.

=head2 environment_wait

Returns 0.2, the seconds between two attempts to take the lock of an
environment that another run holds.

=head2 config_class

Returns L<SimpiCI::Config>, the class with the rules the settings of a
runner are held to.

=head2 event_class

Returns C<SimpiCI::Event>, the class L</run> takes an event of. The one
place that names it.

=head2 container_label

  my $label = $runner->container_label($run);
  my $label = $runner->container_label;

Returns the label of the containers of a run, C<simpici.run=INSTANCE.RUN>,
or without a run the label of every container of this store,
C<simpici.instance=INSTANCE>. Croaks with C<invalid run> for what is no run
number.

=head2 remove_containers

  my $removed = $runner->remove_containers($run);
  my $removed = $runner->remove_containers;

Removes the containers that carry L</container_label>, those of one run or
without a run those of every run of this store, with C<docker kill> and
C<docker rm -f>, and returns how many there were. It asks C<docker ps> for
the containers with exactly that label, passes on only what looks like the
id of a container, and asks again afterwards. Containers without the label,
and so those of another store on the same daemon, are never named to
C<docker kill> or C<docker rm>. They are killed before they are removed
because not every daemon kills at once what it is told to remove: Podman
gives a container ten seconds to stop first.

Croaks with C<cannot list containers> and the reason if C<docker ps> fails,
is not over within L</docker_timeout> seconds or answers anything but ids,
and with C<containers left with the label> if some are still listed
L</termination_grace> seconds after they were removed: a daemon that removes
a killed container by itself may list it a moment longer. Returns 0 without
asking if there is no C<docker> in C<PATH>: the executor finds it in the
same way and then started none.

Without a run it must not be called while a run is executed on the store.

=head2 remove_orphaned_containers

  my $removed = $runner->remove_orphaned_containers;

Removes the containers of every run of this store with L</remove_containers>
if a file below C<containers/> names a run whose containers nobody removed,
and then removes the files. Returns how many containers there were, and 0
without asking docker if there is no such file. Croaks as
L</remove_containers> does, and the files stay then.

It must not be called while a run is executed on the store, and so only by
a caller that is the only one to run on it, as C<simpici-worker> is by its
lock. C<run> does not call it: C<simpici> and C<simpicid> take no such lock,
and the containers of another run of theirs on the same store would be
removed with the orphaned ones.

=head2 end_by

  $runner->end_by('TERM');

Sends this process one of L</stop_signals>, as C<run> does for a signal it
took during a run. With no handler in place that ends the process. With
one, the handler runs and C<end_by> returns. A process the signal has no
effect on
although nothing handles it, as the first process of a container, is ended
with the exit code 128 plus the signal. Croaks with C<invalid signal> for
any other signal.

=head2 stop_signals

Returns the signals that end a run when the supervisor receives them:
C<TERM>, C<INT> and C<HUP>.

=head2 stop_signals_in_effect

Returns those of L</stop_signals> that the process does not ignore at the
moment. A signal its caller chose to ignore, as C<HUP> under C<nohup>, gets
no handler and ends no run.

=head2 termination_grace

Returns 5, the seconds a process group has to end after C<TERM> before it is
sent C<KILL>. An executor that is ended needs them to kill and remove the
containers it started; what it does not get to, L</remove_containers> does.

=head2 docker_timeout

Returns 30, the seconds one C<docker> command of L</remove_containers> may
take.

=cut
