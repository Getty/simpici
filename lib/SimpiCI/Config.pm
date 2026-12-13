package SimpiCI::Config;
our $VERSION = '0.001';

use strict;
use warnings;

# ABSTRACT: Reading a configuration file and the rules of its settings

use JSON::MaybeXS;
use Path::Tiny qw( path );

# The settings at the top of a configuration, in the order they are checked
# and reported, each with the kind of value it takes. "repositories" is the
# one key that is no setting: its entries have rules of their own.
sub setting_kinds {
  return (
    mode                 => 'mode',
    root                 => 'text',
    interval             => 'seconds',
    timeout              => 'seconds',
    ls_remote_timeout    => 'seconds',
    request_read_timeout => 'seconds',
    poke_listen          => 'endpoint',
    runner               => 'text'
  );
}

sub setting_names {
  my ( $class ) = @_;

  my @kinds = $class->setting_kinds;
  return @kinds[ grep { $_ % 2 == 0 } 0 .. $#kinds ];
}

sub modes { qw( local dispatcher ) }

# The mode of a configuration, or nothing if what it says is none.
sub mode {
  my ( $class, $config ) = @_;

  my $mode = $config->{mode} // 'local';
  return if ref $mode;
  return ( grep { $_ eq $mode } $class->modes )[0];
}

sub positive_integer {
  my ( $class, $value ) = @_;

  return defined $value && !ref $value && $value =~ /\A[1-9][0-9]*\z/ ? 1 : 0;
}

sub endpoint_valid {
  my ( $class, $value ) = @_;

  return unless defined $value && !ref $value;
  my ( $address, $port ) = $value =~ /\A([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?):([1-9][0-9]{0,4})\z/;
  return defined $address && $port <= 65535 ? 1 : 0;
}

# Why a setting cannot be used, or nothing. Like the rules of SimpiCI::Event
# it gives its reason and never the value: what stands in the wrong place of
# a configuration may be a token.
sub setting_rejection {
  my ( $class, $config, $name ) = @_;

  my %kind = $class->setting_kinds;
  my $kind = $kind{$name} // return $name.' is no setting';
  my $value = $config->{$name};
  unless (defined $value) {
    # simpicid would take ./var, and simpici-dispatch, which has no such
    # default, another directory or none.
    return 'root is required in dispatcher mode'
      if $name eq 'root' && ( $class->mode($config) // '' ) eq 'dispatcher';
    return;
  }
  return $kind eq 'seconds' ? ( $class->positive_integer($value) ? () : $name.' must be a positive integer' )
    : $kind eq 'endpoint' ? ( $class->endpoint_valid($value) ? () : $name.' must be an address and port' )
    : $kind eq 'mode' ? ( defined $class->mode($config) ? ()
      : 'mode must be '.join(' or ', map { '"'.$_.'"' } $class->modes) )
    : ( !ref $value && length $value ? () : $name.' must be a nonempty string' );
}

# The phases of the executor, in their order.
sub phases { qw( prepare build test package publish deploy ) }

# The settings of an entry of "repositories" beside what names and selects
# the repository, in the order they are checked and reported.
sub repository_setting_names { qw( jobs_dir interval timeout docker_phases secret_phases environment github_status ) }

# Those of them that only a local run can follow: the executor of a worker is
# not told of them.
sub local_repository_settings { qw( jobs_dir docker_phases secret_phases environment github_status ) }

sub environment_keys { qw( name up down phases down_timeout ) }

sub github_status_keys { qw( context token_file repository api_url target_url ) }

# The job directory as the executor takes it in SIMPICI_JOBS_DIR.
sub jobs_dir_valid {
  my ( $class, $value ) = @_;

  return defined $value && !ref $value && $value =~ /\A[A-Za-z0-9_.-]+\z/
    && $value !~ /\A-/ && $value ne '.' && index($value, '..') < 0 ? 1 : 0;
}

# The name of an environment is part of the names of its files.
sub environment_name_valid {
  my ( $class, $value ) = @_;

  return defined $value && !ref $value && $value =~ /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/ ? 1 : 0;
}

# Why a setting of an entry of "repositories" cannot be used: a list of
# reasons, empty if it can or is not there. As for the top-level settings,
# no reason repeats a value.
sub repository_setting_rejections {
  my ( $class, $repository, $name ) = @_;

  my $value = $repository->{$name};
  return unless defined $value;
  if ($name eq 'interval' || $name eq 'timeout') {
    return $class->positive_integer($value) ? () : $name.' must be a positive integer';
  }
  if ($name eq 'jobs_dir') {
    return $class->jobs_dir_valid($value) ? ()
      : 'jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."';
  }
  return $class->_phases_rejection($name, $value, 0) if $name eq 'docker_phases' || $name eq 'secret_phases';
  return $class->_environment_rejections($value) if $name eq 'environment';
  return $class->_github_status_rejections($repository, $value) if $name eq 'github_status';
  return $name.' is no setting of a repository';
}

sub _phases_rejection {
  my ( $class, $name, $value, $needed ) = @_;

  my %phase = map { $_ => 1 } $class->phases;
  my $phases = ref $value eq 'ARRAY' && !grep { !defined || ref || !$phase{$_} } @$value;
  return if $phases && ( @$value || !$needed );
  return $name.' must be a list of '.( $needed ? 'at least one of ' : '' )
    .'the phases '.join(', ', $class->phases);
}

sub _environment_rejections {
  my ( $class, $environment ) = @_;

  return 'environment must be an object' unless ref $environment eq 'HASH';
  my @rejections;
  push @rejections, 'environment name must be 1 to 64 letters, digits, "_" and "-", beginning with a letter or digit'
    unless $class->environment_name_valid($environment->{name});
  for my $command (qw( up down )) {
    my $argv = $environment->{$command};
    my $strings = ref $argv eq 'ARRAY' && @$argv && !grep { !defined || ref } @$argv;
    push @rejections, 'environment '.$command.' must be a list of strings that begins with an absolute path'
      unless $strings && $argv->[0] =~ m{\A/};
  }
  push @rejections, map { 'environment '.$_ } $class->_phases_rejection('phases', $environment->{phases}, 1);
  push @rejections, 'environment down_timeout must be a positive integer'
    if defined $environment->{down_timeout} && !$class->positive_integer($environment->{down_timeout});
  return @rejections;
}

sub _github_status_rejections {
  my ( $class, $repository, $status ) = @_;

  return 'github_status must be an object' unless ref $status eq 'HASH';
  my @rejections;
  my $context = $status->{context};
  push @rejections, 'github_status context is required'
    unless defined $context && !ref $context && length $context && $context !~ /[\x00-\x1f\x7f]/;
  push @rejections, 'github_status token_file must name a readable one-line token file'
    unless defined $class->github_status_token($status->{token_file});
  push @rejections, 'github_status repository must be owner/name or derivable from a github.com clone_url'
    unless defined $class->github_repository($status->{repository}, $repository->{clone_url});
  my $api_url = $status->{api_url};
  push @rejections, 'github_status api_url must be an HTTPS URL'
    if defined $api_url && ( ref $api_url || $api_url !~ m{\Ahttps://[^/\@?#\x00-\x20\x7f]+(?:/[^?#\x00-\x20\x7f]*)?\z} );
  my $target_url = $status->{target_url};
  push @rejections, 'github_status target_url must be a nonempty one-line template containing "{run}"'
    if defined $target_url && ( ref $target_url || !length $target_url
      || $target_url =~ /[\x00-\x1f\x7f]/ || index($target_url, '{run}') < 0 );
  return @rejections;
}

sub github_status_token {
  my ( $class, $file ) = @_;

  return unless defined $file && !ref $file && length $file;
  my $token = eval { path($file)->slurp_raw };
  return unless defined $token && $token =~ /\A[^\r\n\0]+\r?\n?\z/;
  $token =~ s/\r?\n\z//;
  return $token;
}

sub github_repository_valid {
  my ( $class, $repository ) = @_;

  return unless defined $repository && !ref $repository
    && $repository =~ /\A([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)\z/;
  return $1 ne '.' && $1 ne '..' && $2 ne '.' && $2 ne '..' ? 1 : 0;
}

sub github_repository {
  my ( $class, $repository, $clone_url ) = @_;

  return $class->github_repository_valid($repository) ? $repository : undef
    if defined $repository;
  return unless defined $clone_url && !ref $clone_url;
  my ( $owner, $name ) = $clone_url =~ m{\Ahttps?://github\.com(?::[0-9]+)?/([^/]+)/([^/]+)\z}i;
  ( $owner, $name ) = $clone_url =~ m{\Assh://(?:[^/\@]+\@)?github\.com(?::[0-9]+)?/([^/]+)/([^/]+)\z}i
    unless defined $owner;
  ( $owner, $name ) = $clone_url =~ m{\A(?:[^/\@:]+\@)?github\.com:([^/]+)/([^/]+)\z}i
    unless defined $owner;
  return unless defined $owner;
  $name =~ s/\.git\z//;
  my $derived = $owner.'/'.$name;
  return $class->github_repository_valid($derived) ? $derived : undef;
}

# Returns the decoded configuration, or nothing and the reason. The reason
# repeats nothing of the file: the decoder would quote the text around the
# place it stopped at.
sub read {
  my ( $class, $file ) = @_;

  my $text = eval { path($file)->slurp_utf8 };
  unless (defined $text) {
    my $error = $@;
    return ( undef, 'cannot read the configuration: '
      .( ref $error eq 'Path::Tiny::Error' ? $error->{err} : 'it is no text in UTF-8' ) );
  }
  my $config;
  unless (eval { $config = JSON::MaybeXS->new(allow_nonref => 1)->decode($text); 1 }) {
    my ( $offset ) = $@ =~ /\bcharacter offset ([0-9]+)/;
    return ( undef, 'configuration is no JSON'
      .( defined $offset ? ': the decoder stopped at character '.$offset : '' ) );
  }
  return ( undef, 'configuration must be an object' ) unless ref $config eq 'HASH';
  return $config;
}

1;

=head1 NAME

SimpiCI::Config - reading a configuration file and the rules of its settings

=head1 SYNOPSIS

  my ( $config, $reason ) = SimpiCI::Config->read('/etc/simpici/dispatcher.json');
  my $rejection = SimpiCI::Config->setting_rejection($config, 'timeout');

=head1 DESCRIPTION

The one place for how a configuration file is read and for what its
top-level settings may hold. C<simpicid>, C<simpici> and C<simpici-dispatch>
read the same file independently of each other; they read it through this
class, and whoever uses a setting asks here whether it can be used, so that
the daemon, its C<--check> and the worker endpoint cannot disagree about it.

No reason this class gives repeats a value of the configuration. A value in
the wrong place may be a credential, and the reason of C<simpici-dispatch>
travels to a log.

The entries of C<repositories> are checked by
L<SimpiCI::App::Eventd/check_repositories> and their secret grants by
L<SimpiCI::Dispatcher/problems>; L<SimpiCI::App::Eventd/check> puts the
three together.

=head1 SETTINGS

=over 4

=item C<mode>

C<local> or C<dispatcher>, written exactly so. Without it the mode is
C<local>.

=item C<root>

The state root, a nonempty string. C<simpicid> takes F<./var> without it; in
dispatcher mode it is required, because C<simpici-dispatch> has no default
and would look for the queue elsewhere.

=item C<interval>, C<timeout>, C<ls_remote_timeout>, C<request_read_timeout>

Seconds, each a positive integer: the pause between two polling cycles (60
without the setting), the limit of the executor of one run (3600), of
reading the refs of one repository (60) and of reading one request of a
worker (30). A JSON C<null> counts as a setting that is not there.

=item C<poke_listen>

Optional internal UDP C<address:port> for a relay poke receiver. Without it,
C<simpicid> creates no socket and waits as it did before this setting. IPv6
literals are not part of this small configuration format.

=item C<runner>

The path of the executor, a nonempty string. Whether there is an executable
file at that path is not asked: only a run finds that out.

=back

=head1 REPOSITORY SETTINGS

An entry of C<repositories> may carry settings of its own beside what names
and selects the repository. L</repository_setting_rejections> holds their
rules; a JSON C<null> counts as a setting that is not there.

=over 4

=item C<interval>, C<timeout>

Seconds, each a positive integer, in place of the top-level setting of that
name for this entry: how long after the end of a cycle that polled it the
entry is due again, and the limit of one of its runs. Both modes follow
them; in dispatcher mode a claim takes the timeout of the entry its grants
come from.

=item C<jobs_dir>

The directory of the checkout the jobs come from, in place of F<.cicd>: one
directory name of letters, digits, C<.>, C<_> and C<->, not beginning with
C<->, not C<.> and without C<..>.

=item C<docker_phases>, C<secret_phases>

Lists of phases, each possibly empty: the phases that get the container
engine socket (C<build> and C<publish> without the setting) and those that
get the secrets file (C<publish> and C<deploy>).

=item C<environment>

An object: an environment that is brought up before the jobs of a run and
taken down after them, whatever their end. C<name> (1 to 64 letters,
digits, C<_> and C<->, beginning with a letter or digit) names its lock and
marker, so entries with the same name share one environment and never use it
at the same time. C<up> and C<down> are commands, each a list of strings
whose first is an absolute path. C<phases> lists the phases, at least one,
that see the handover directory under F</environment>. C<down_timeout> is
the limit of C<down> in seconds, 900 without it.

=item C<github_status>

An object for a GitHub commit status of each local run. C<context> and
C<token_file> are required. C<repository> may name C<owner/name>; without it
the name is derived only from a C<github.com> clone URL. C<api_url> defaults
to C<https://api.github.com> and may select a GitHub Enterprise HTTPS API.
C<target_url> is an optional one-line template containing C<{run}>.

=back

C<jobs_dir>, C<docker_phases>, C<secret_phases>, C<environment> and
C<github_status> are settings of local mode only
(L</local_repository_settings>): the executor of a worker is not told of
them.

=head1 METHODS

=head2 read

  my ( $config, $reason ) = SimpiCI::Config->read($file);

Reads and decodes a configuration file. Returns the decoded object, or
nothing and one of these reasons:

  cannot read the configuration: No such file or directory
  configuration is no JSON: the decoder stopped at character 212
  configuration must be an object

It does not croak for a file that cannot be used, and the reason holds no
text of the file.

=head2 setting_kinds

Returns the names of the top-level settings, each followed by the kind of
value it takes, in the order they are checked in. C<repositories> is not
among them.

=head2 setting_names

Returns the names alone, in the same order.

=head2 setting_rejection

  my $reason = SimpiCI::Config->setting_rejection($config, $name);

Returns why the setting of that name cannot be used, or nothing if it can or
is not there:

  timeout must be a positive integer
  mode must be "local" or "dispatcher"
  root must be a nonempty string
  root is required in dispatcher mode

=head2 modes

Returns the two modes, C<local> and C<dispatcher>.

=head2 mode

  my $mode = SimpiCI::Config->mode($config);

Returns the mode of a decoded configuration, C<local> without the setting,
or nothing if the setting names none of L</modes>.

=head2 positive_integer

  my $usable = SimpiCI::Config->positive_integer($value);

True for a number or a string of decimal digits that does not begin with 0,
and for nothing else: not for 0, a fraction, a boolean or a list.

=head2 endpoint_valid

  my $usable = SimpiCI::Config->endpoint_valid('127.0.0.1:7480');

True for an ASCII DNS name or IPv4 address and a port from 1 through 65535.

=head2 phases

Returns the six phases of the executor, in their order.

=head2 repository_setting_names

Returns the names of the L</REPOSITORY SETTINGS>, in the order they are
checked in.

=head2 local_repository_settings

Returns those of them that dispatcher mode refuses.

=head2 environment_keys

Returns the keys an C<environment> may have.

=head2 github_status_keys

Returns the keys a C<github_status> object may have.

=head2 github_status_token

  my $token = SimpiCI::Config->github_status_token($file);

Reads and returns the one nonempty line of a token file, without its optional
line end, or nothing if the file or its content cannot be used. The caller
does not receive the reason, so no error text can repeat the path.

=head2 github_repository

  my $repository = SimpiCI::Config->github_repository($configured, $clone_url);

Returns an explicit C<owner/name>, or derives it from an HTTP(S), SSH URL or
SSH address whose host is exactly C<github.com>. Returns nothing for another
host or a value that is not C<owner/name>.

=head2 github_repository_valid

True for an C<owner/name> that can be put into a GitHub status endpoint.

=head2 jobs_dir_valid

  my $usable = SimpiCI::Config->jobs_dir_valid($value);

True for a job directory the executor takes in C<SIMPICI_JOBS_DIR>.

=head2 environment_name_valid

  my $usable = SimpiCI::Config->environment_name_valid($value);

True for a name an environment may have.

=head2 repository_setting_rejections

  my @reasons = SimpiCI::Config->repository_setting_rejections($repository, $name);

Returns why the setting of that name of one entry of C<repositories> cannot
be used, or nothing if it can or is not there. An environment may have
several reasons at once:

  timeout must be a positive integer
  jobs_dir must be one directory name of letters, digits, ".", "_" and "-", not beginning with "-" and without ".."
  secret_phases must be a list of the phases prepare, build, test, package, publish, deploy
  environment up must be a list of strings that begins with an absolute path
  environment phases must be a list of at least one of the phases prepare, build, test, package, publish, deploy

Like L</setting_rejection> it never repeats a value.

=cut
