package SimpiCI::App::Relay;
our $VERSION = '0.001';

# ABSTRACT: Implementation of the SimpiCI GitHub webhook relay

use strict;
use warnings;

use Carp qw( croak );
use Digest::SHA qw( hmac_sha256_hex );
use Getopt::Long qw( GetOptionsFromArray );
use HTTP::Tiny;
use IO::Select;
use IO::Socket::INET;
use IO::Socket::SSL;
use JSON::MaybeXS;
use Net::SSLeay;
use Path::Tiny qw( path );
use Pod::Usage qw( pod2usage );
use SimpiCI::Config;
use SimpiCI::Event;
use SimpiCI::Source::GitPoll;
use Time::HiRes qw( time );

sub config_class { 'SimpiCI::Config' }

sub event_class { 'SimpiCI::Event' }

sub ref_matcher_class { 'SimpiCI::Source::GitPoll' }

sub udp_socket_class { 'IO::Socket::INET' }

sub listen_socket_class { 'IO::Socket::INET' }

sub http_class { 'HTTP::Tiny' }

sub github_api_base { 'https://api.github.com' }

sub header_limit { 16 * 1024 }

sub body_limit { 1024 * 1024 }

sub read_deadline { 10 }

# GitHub Events pages have at most 100 entries. Keeping this page and its
# predecessor covers overlap without an unbounded process-lifetime cache.
sub event_seen_page_limit { 100 }

sub config_keys { qw( listen secret_file targets routes events token_file ) }

sub route_keys { qw( repository refs target as ) }

sub event_keys { qw( account kind interval ) }

sub run {
  my ( $class, @arguments ) = @_;

  my ( $config_path, $check, $help, $man );
  GetOptionsFromArray(
    \@arguments,
    'config=s' => \$config_path,
    'check'    => \$check,
    'help|h'   => \$help,
    'man'      => \$man,
  ) or pod2usage(-input => __FILE__, -exitval => 64, -verbose => 1);
  pod2usage(-input => __FILE__, -exitval => 0, -verbose => 1) if $help;
  pod2usage(-input => __FILE__, -exitval => 0, -verbose => 2) if $man;
  pod2usage(-input => __FILE__, -exitval => 64, -verbose => 1,
    -message => 'A configuration file is required.') unless $config_path;

  umask 0077;
  my ( $config, $unreadable ) = $class->read_config($config_path);
  my ( $errors, $warnings ) = defined $unreadable
    ? ( [ __PACKAGE__.' '.$unreadable ], [] ) : $class->check($config);
  return $class->report($errors, $warnings) if $check;
  croak $errors->[0] if @$errors;
  warn "simpici-relay: warning: $_\n" for @$warnings;
  my $listener = $class->open_listener($config);
  my $select = IO::Select->new($listener);
  my $events_state = {};
  while (1) {
    warn $_ for $class->poll_events($config, $events_state, time)->@*;
    my $timeout = $class->events_wait($config, $events_state, time);
    my @ready = $select->can_read($timeout);
    next unless @ready;
    my $connection = $listener->accept;
    next unless $connection;
    $class->serve_connection($config, $connection);
  }
}

sub report {
  my ( $class, $errors, $warnings ) = @_;

  print STDERR 'simpici-relay: '.$_."\n" for @$errors;
  print STDERR 'simpici-relay: warning: '.$_."\n" for @$warnings;
  return @$errors ? 1 : 0;
}

sub open_listener {
  my ( $class, $config ) = @_;

  my ( $address, $port ) = $class->_endpoint_parts($config->{listen} // '127.0.0.1:8080');
  my $listener = $class->listen_socket_class->new(
    LocalAddr => $address,
    LocalPort => $port,
    Listen    => 10,
    Proto     => 'tcp',
    ReuseAddr => 1,
  );
  croak __PACKAGE__.' cannot listen for webhook deliveries: '.$! unless $listener;
  return $listener;
}

sub events_wait {
  my ( $class, $config, $state, $now ) = @_;

  my $events = $config->{events} // return;
  my @due;
  for my $event ($events->@*) {
    my $key = $event->{kind}."\0".$event->{account};
    my $account_due = $state->{$key}{due};
    push @due, defined $account_due ? $account_due : $now;
  }
  return unless @due;
  my $earliest = $due[0];
  for my $due (@due) {
    $earliest = $due if $due < $earliest;
  }
  return $earliest > $now ? $earliest - $now : 0;
}

sub read_config {
  my ( $class, $file ) = @_;

  return $class->config_class->read($file);
}

# Returns relay configuration errors and warnings without ever repeating a
# configuration value: the secret-file values and target addresses do not
# belong in a process manager log.
sub check {
  my ( $class, $config ) = @_;

  return ( [ __PACKAGE__.' configuration must be an object' ], [] ) unless ref $config eq 'HASH';
  my @errors;
  push @errors, __PACKAGE__.' listen must be an address and port'
    if defined $config->{listen} && !$class->endpoint_valid($config->{listen});
  push @errors, __PACKAGE__.' secret_file must name a readable one-line secret file'
    unless $class->secret_file_valid($config->{secret_file});
  push @errors, $class->_target_problems($config);
  push @errors, $class->_route_problems($config);
  push @errors, $class->_event_problems($config);
  return ( \@errors, [ $class->_unknown_keys($config, [ $class->config_keys ]) ] );
}

sub endpoint_valid {
  my ( $class, $value ) = @_;

  return $class->config_class->endpoint_valid($value);
}

sub secret_file_valid {
  my ( $class, $file ) = @_;

  return defined $class->secret_from_file($file) ? 1 : 0;
}

sub secret_from_file {
  my ( $class, $file ) = @_;

  return unless defined $file && !ref $file && length $file;
  my $secret = eval { path($file)->slurp_raw };
  return unless defined $secret && $secret =~ /\A[^\r\n]+\r?\n?\z/;
  $secret =~ s/\r?\n\z//;
  return $secret;
}

# Events are a lossy safety net. Its state exists only for this process:
# after a restart the first page is intentionally poked once more. Per account,
# handled IDs of only the current and preceding page remain for overlap.
sub poll_events {
  my ( $class, $config, $state, $now ) = @_;

  $state //= {};
  $now //= time;
  my $events = $config->{events} // return [];
  for my $event ($events->@*) {
    my $key = $event->{kind}."\0".$event->{account};
    $state->{$key} //= { seen => {} };
  }
  my %http_arguments = (
    timeout    => 10,
    verify_SSL => 1,
  );
  my $token_unreadable;
  if (defined $config->{token_file}) {
    my $token = $class->secret_from_file($config->{token_file});
    if (defined $token) {
      $http_arguments{default_headers} = { authorization => 'Bearer '.$token };
    } else {
      $token_unreadable = 1;
    }
  }
  my @logs;
  my $token_failed;
  my $attempted;
  for my $event ($events->@*) {
    last if $attempted;
    my $key = $event->{kind}."\0".$event->{account};
    my $entry = $state->{$key};
    next if defined $entry->{due} && $entry->{due} > $now;
    $attempted = 1;
    if ($token_unreadable) {
      $entry->{due} = $now + $event->{interval};
      $token_failed = 1;
      next;
    }
    my %headers = (accept => 'application/vnd.github+json');
    $headers{'if-none-match'} = $entry->{etag} if defined $entry->{etag};
    my $response = eval { $class->http_class->new(%http_arguments)
      ->request('GET', $class->_events_url($event), { headers => \%headers }) };
    unless (ref $response eq 'HASH') {
      $entry->{due} = $now + $event->{interval};
      push @logs, "simpici-relay: Events API poll failed\n";
      next;
    }
    my $poll_interval = $class->_events_poll_interval($response, $event->{interval});
    $entry->{due} = $now + $poll_interval;
    my $etag = $response->{headers}{etag};
    $etag = undef if ref $etag;
    if ($response->{status} == 304) {
      $entry->{etag} = $etag if defined $etag;
      next;
    }
    unless ($response->{status} == 200) {
      push @logs, "simpici-relay: Events API poll failed\n";
      next;
    }
    my $received;
    unless (eval { $received = JSON::MaybeXS->new->decode($response->{content}); 1 } && ref $received eq 'ARRAY') {
      push @logs, "simpici-relay: Events API returned invalid response\n";
      next;
    }
    my $complete = 1;
    my %completed;
    for my $received_event (@$received) {
      next unless ref $received_event eq 'HASH';
      my $id = $received_event->{id};
      next unless defined $id && !ref $id && length $id;
      if ($entry->{seen}{$id} || $completed{$id}) {
        $completed{$id} = 1;
        next;
      }
      my $type = $received_event->{type};
      unless (defined $type && !ref $type && $type eq 'PushEvent') {
        $completed{$id} = 1;
        next;
      }
      my $repository = ref $received_event->{repo} eq 'HASH' ? $received_event->{repo}{name} : undef;
      my $ref = ref $received_event->{payload} eq 'HASH' ? $received_event->{payload}{ref} : undef;
      my $route = $class->route($config, $repository, $ref);
      unless ($route) {
        $completed{$id} = 1;
        next;
      }
      if ($class->send_poke($route)) {
        $completed{$id} = 1;
      } else {
        $complete = 0;
        push @logs, "simpici-relay: could not send poke\n";
      }
    }
    my @completed = sort keys %completed;
    my $limit = $class->event_seen_page_limit;
    splice @completed, $limit if @completed > $limit;
    my %current_page = map { $_ => 1 } @completed;
    my $previous_page = $entry->{recent_page} // {};
    $entry->{seen} = { $previous_page->%*, %current_page };
    $entry->{recent_page} = \%current_page;
    $entry->{etag} = $etag if $complete && defined $etag;
  }
  push @logs, "simpici-relay: cannot read Events token\n" if $token_failed;
  return \@logs;
}

sub _events_url {
  my ( $class, $event ) = @_;

  return $class->github_api_base.'/'.$event->{kind}.'/'.$event->{account}.'/events';
}

sub _events_poll_interval {
  my ( $class, $response, $configured ) = @_;

  my $server = $response->{headers}{'x-poll-interval'};
  $server = $server->[-1] if ref $server eq 'ARRAY';
  return $configured unless $class->config_class->positive_integer($server);
  return $server > $configured ? $server : $configured;
}

# The public-facing transport reads one complete HTTP/1 request, with no
# keep-alive or chunked transfer support, and closes it after one fixed reply.
# A slow sender cannot consume an accepting process without limit.
sub serve_connection {
  my ( $class, $config, $connection ) = @_;

  my $expired;
  my ( $request, $read_response );
  {
    local $SIG{ALRM} = sub { $expired = 1 };
    alarm $class->read_deadline;
    ( $request, $read_response ) = $class->_read_http_request($connection, \$expired);
    alarm 0;
  }
  my $response = $expired ? $class->_response(408, 'request timeout')
    : $read_response // $class->handle_delivery($config, $request);
  $class->_write_http_response($connection, $response);
  warn $response->{log} if defined $response->{log};
  close $connection;
  return;
}

sub _read_http_request {
  my ( $class, $connection, $expired ) = @_;

  my $input = '';
  my $header_end;
  while (!defined $header_end) {
    return ( undef, $class->_response(408, 'request timeout') ) if $$expired;
    return ( undef, $class->_response(431, 'headers too large') ) if length($input) > $class->header_limit;
    my $read = sysread($connection, my $chunk, 8192);
    return ( undef, $class->_response(408, 'request timeout') ) if $$expired;
    next if !defined $read && $!{EINTR};
    return ( undef, $class->_response(400, 'invalid request') ) unless defined $read && $read;
    $input .= $chunk;
    my $found = index($input, "\r\n\r\n");
    $header_end = $found if $found >= 0;
  }
  my $header_bytes = $header_end + 4;
  return ( undef, $class->_response(431, 'headers too large') )
    if $header_bytes > $class->header_limit;
  my @lines = split /\r\n/, substr($input, 0, $header_end), -1;
  my $request_line = shift @lines // '';
  my ( $method ) = $request_line =~ /\A([A-Z]+) [^ ]+ HTTP\/1\.[01]\z/;
  return ( undef, $class->_response(400, 'invalid request') ) unless defined $method;
  my %headers;
  for my $line (@lines) {
    my ( $name, $value ) = $line =~ /\A([^:\s]+):[ \t]*(.*)\z/;
    return ( undef, $class->_response(400, 'invalid request') ) unless defined $name;
    $name = lc $name;
    return ( undef, $class->_response(400, 'invalid request') ) if exists $headers{$name};
    $headers{$name} = $value;
  }
  return ( undef, $class->_response(400, 'invalid request') )
    if exists $headers{'transfer-encoding'};
  return ({ method => $method, headers => \%headers, body => '' }, undef)
    unless $method eq 'POST';
  my $length = $headers{'content-length'};
  return ( undef, $class->_response(400, 'invalid request') )
    unless defined $length && $length =~ /\A(?:0|[1-9][0-9]*)\z/;
  return ( undef, $class->_response(413, 'payload too large') ) if $length > $class->body_limit;
  my $body = substr($input, $header_bytes);
  return ( undef, $class->_response(413, 'payload too large') ) if length($body) > $class->body_limit;
  while (length($body) < $length) {
    return ( undef, $class->_response(408, 'request timeout') ) if $$expired;
    my $read = sysread($connection, my $chunk, $length - length($body));
    return ( undef, $class->_response(408, 'request timeout') ) if $$expired;
    next if !defined $read && $!{EINTR};
    return ( undef, $class->_response(400, 'invalid request') ) unless defined $read && $read;
    $body .= $chunk;
  }
  $body = substr($body, 0, $length);
  return ({ method => $method, headers => \%headers, body => $body }, undef);
}

sub _write_http_response {
  my ( $class, $connection, $response ) = @_;

  my %reason = (
    200 => 'OK',
    202 => 'Accepted',
    400 => 'Bad Request',
    401 => 'Unauthorized',
    405 => 'Method Not Allowed',
    408 => 'Request Timeout',
    413 => 'Payload Too Large',
    431 => 'Request Header Fields Too Large',
    503 => 'Service Unavailable',
  );
  my $body = $response->{body};
  my $text = 'HTTP/1.1 '.$response->{status}.' '.($reason{ $response->{status} } // 'Error')."\r\n"
    .'Content-Length: '.length($body)."\r\n"
    ."Content-Type: text/plain; charset=utf-8\r\nConnection: close\r\n\r\n".$body;
  local $SIG{PIPE} = 'IGNORE';
  print {$connection} $text;
  return;
}

# Verifies a raw GitHub webhook body before asking a JSON decoder to inspect
# it. The caller writes the optional fixed log line, never an exception or
# part of the untrusted delivery.
sub handle_delivery {
  my ( $class, $config, $request ) = @_;

  return $class->_response(405, 'method not allowed')
    unless ref $request eq 'HASH' && ( $request->{method} // '' ) eq 'POST';
  my $headers = $request->{headers};
  my $body = $request->{body};
  return $class->_response(400, 'invalid request')
    unless ref $headers eq 'HASH' && defined $body && !ref $body;
  my $delivery = $headers->{'x-github-delivery'};
  my $signature = $headers->{'x-hub-signature-256'};
  my $secret = $class->secret_from_file($config->{secret_file});
  return $class->_response(503, 'unavailable') unless defined $secret;
  unless ($class->valid_signature($signature, $body, $secret)) {
    my $log = 'simpici-relay: rejected delivery';
    $log .= ' '.$delivery if $class->_delivery_id_valid($delivery);
    return $class->_response(401, 'unauthorized', log => $log."\n");
  }
  my $event = $headers->{'x-github-event'} // '';
  return $class->_response(200, 'ok') if $event eq 'ping';
  return $class->_response(202, 'accepted') unless $event eq 'push';
  my $payload;
  return $class->_response(400, 'invalid request')
    unless eval { $payload = JSON::MaybeXS->new->decode($body); 1 } && ref $payload eq 'HASH';
  my $github_repository = $payload->{repository};
  my $repository = ref $github_repository eq 'HASH' ? $github_repository->{full_name} : undef;
  my $route = $class->route($config, $repository, $payload->{ref});
  return $class->_response(202, 'accepted') unless $route;
  return $class->_response(202, 'accepted', log => "simpici-relay: could not send poke\n")
    unless $class->send_poke($route);
  return $class->_response(202, 'accepted');
}

sub valid_signature {
  my ( $class, $provided, $body, $secret ) = @_;

  return unless defined $provided && !ref $provided && $provided =~ /\Asha256=[0-9a-f]{64}\z/;
  my $calculated = 'sha256='.hmac_sha256_hex($body, $secret);
  return $class->constant_time_equals($provided, $calculated);
}

sub constant_time_equals {
  my ( $class, $left, $right ) = @_;

  return unless defined $left && defined $right && length($left) == length($right);
  my $difference = 0;
  $difference |= ord(substr($left, $_, 1)) ^ ord(substr($right, $_, 1)) for 0 .. length($left) - 1;
  return !$difference;
}

sub _response {
  my ( $class, $status, $body, %additional ) = @_;

  return { status => $status, body => $body, %additional };
}

sub _delivery_id_valid {
  my ( $class, $delivery ) = @_;

  return defined $delivery && !ref $delivery && $delivery =~ /\A[A-Za-z0-9-]{1,128}\z/ ? 1 : 0;
}

# First match wins, so a narrow environment route belongs before its normal
# instance fallback. The route is the only webhook detail that crosses into
# the internal network.
sub route {
  my ( $class, $config, $repository, $ref ) = @_;

  return unless $class->_route_repository_valid($repository);
  return unless defined $ref && !ref $ref;
  return if defined $class->event_class->ref_rejection($ref);
  for my $route ($config->{routes}->@*) {
    next unless $class->_route_matches_repository($route->{repository}, $repository);
    next unless $class->ref_matcher_class->ref_matches($ref, $route->{refs});
    return {
      target     => $route->{target},
      address    => $config->{targets}{ $route->{target} },
      repository => $route->{as} // $repository,
      ref        => $ref,
    };
  }
  return;
}

# One datagram is deliberately all the relay gives an internal daemon. It is
# unauthenticated by design: a forged poke only causes a rate-limited poll.
sub send_poke {
  my ( $class, $poke ) = @_;

  return unless ref $poke eq 'HASH';
  my ( $address, $port ) = $class->_endpoint_parts($poke->{address});
  return unless defined $address;
  return unless defined $poke->{repository} && !ref $poke->{repository}
    && defined $poke->{ref} && !ref $poke->{ref};
  my $body = JSON::MaybeXS->new(canonical => 1)->encode({
    repository => $poke->{repository},
    ref        => $poke->{ref},
  });
  return if length($body) > 512;
  my $socket = $class->udp_socket_class->new(
    PeerAddr => $address,
    PeerPort => $port,
    Proto    => 'udp',
  ) or return;
  my $written = $socket->send($body);
  return defined $written && $written == length($body) ? 1 : 0;
}

sub _route_matches_repository {
  my ( $class, $pattern, $repository ) = @_;

  return $pattern eq $repository unless $pattern =~ /\/\*\z/;
  my $owner = substr($pattern, 0, -2);
  return $repository =~ /\A\Q$owner\E\/[^\/]+\z/ ? 1 : 0;
}

sub _endpoint_parts {
  my ( $class, $endpoint ) = @_;

  return unless $class->endpoint_valid($endpoint);
  return $endpoint =~ /\A(.+):([0-9]+)\z/;
}

sub _target_problems {
  my ( $class, $config ) = @_;

  my $targets = $config->{targets};
  return __PACKAGE__.' targets must be an object with at least one target'
    unless ref $targets eq 'HASH' && keys %$targets;
  my @errors;
  for my $name (sort keys %$targets) {
    push @errors, __PACKAGE__.' target name is invalid'
      unless $class->_target_name_valid($name);
    push @errors, __PACKAGE__.' target '.$class->_target_name_for_message($name).' must be an address and port'
      unless $class->endpoint_valid($targets->{$name});
  }
  return @errors;
}

sub _route_problems {
  my ( $class, $config ) = @_;

  my $routes = $config->{routes};
  return __PACKAGE__.' routes must be a list with at least one route'
    unless ref $routes eq 'ARRAY' && @$routes;
  my @errors;
  for my $index (0 .. $#$routes) {
    my $route = $routes->[$index];
    unless (ref $route eq 'HASH') {
      push @errors, __PACKAGE__.' routes['.$index.'] must be an object';
      next;
    }
    my $where = __PACKAGE__.' routes['.$index.'] ';
    push @errors, $where.'repository must be owner/name or owner/*'
      unless $class->_route_repository_valid($route->{repository});
    my $refs = $route->{refs};
    push @errors, $where.'refs must be a list of ref patterns'
      unless ref $refs eq 'ARRAY' && @$refs && !grep { !defined || ref || !length } @$refs;
    my $target = $route->{target};
    push @errors, $where.'target must name a target'
      unless $class->_target_name_valid($target)
        && ref $config->{targets} eq 'HASH' && exists $config->{targets}{$target};
    push @errors, $where.'as must be a nonempty line of text'
      if defined $route->{as} && ( ref $route->{as} || !length $route->{as}
        || defined $class->event_class->name_rejection($route->{as}) );
    push @errors, $class->_unknown_keys($route, [ $class->route_keys ], $where);
  }
  return @errors;
}

sub _event_problems {
  my ( $class, $config ) = @_;

  my $events = $config->{events};
  my @errors;
  if (defined $events) {
    push @errors, __PACKAGE__.' events must be a list with at least one account'
      unless ref $events eq 'ARRAY' && @$events;
    if (ref $events eq 'ARRAY') {
      for my $index (0 .. $#$events) {
        my $event = $events->[$index];
        unless (ref $event eq 'HASH') {
          push @errors, __PACKAGE__.' events['.$index.'] must be an object';
          next;
        }
        my $where = __PACKAGE__.' events['.$index.'] ';
        push @errors, $where.'account must be a GitHub account name'
          unless defined $event->{account} && !ref $event->{account}
            && $event->{account} =~ /\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/;
        push @errors, $where.'kind must be "users" or "orgs"'
          unless defined $event->{kind} && !ref $event->{kind}
            && ( $event->{kind} eq 'users' || $event->{kind} eq 'orgs' );
        push @errors, $where.'interval must be a positive integer'
          unless $class->config_class->positive_integer($event->{interval});
        push @errors, $class->_unknown_keys($event, [ $class->event_keys ], $where);
      }
    }
    push @errors, __PACKAGE__.' token_file must name a readable one-line token file'
      if defined $config->{token_file} && !$class->secret_file_valid($config->{token_file});
  } elsif (defined $config->{token_file}) {
    push @errors, __PACKAGE__.' token_file is a setting for events only';
  }
  return @errors;
}

sub _target_name_valid {
  my ( $class, $name ) = @_;

  return defined $name && !ref $name && $name =~ /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/ ? 1 : 0;
}

sub _target_name_for_message {
  my ( $class, $name ) = @_;

  return $class->_target_name_valid($name) ? $name : '?';
}

sub _route_repository_valid {
  my ( $class, $repository ) = @_;

  return defined $repository && !ref $repository
    && $repository =~ /\A[A-Za-z0-9][A-Za-z0-9_.-]*\/(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\*)\z/ ? 1 : 0;
}

sub _unknown_keys {
  my ( $class, $object, $known, $prefix ) = @_;

  my %known = map { $_ => 1 } @$known;
  return map { ( $prefix // __PACKAGE__.' ' ).'unknown key '
    .( /\A[A-Za-z0-9_.-]{1,64}\z/ ? $_ : '?' ) }
    sort grep { !$known{$_} } keys %$object;
}

1;

=head1 NAME

SimpiCI::App::Relay - implementation of the SimpiCI GitHub webhook relay

=head1 SYNOPSIS

  simpici-relay --config /etc/simpici/relay.json
  simpici-relay --config /etc/simpici/relay.json --check

=head1 DESCRIPTION

Validates the separate JSON configuration of C<simpici-relay>. It owns no
persistent state: valid webhook deliveries and GitHub Events API responses
become bounded UDP pokes to internal C<simpicid> instances.

=head1 METHODS

=head2 run

  my $status = SimpiCI::App::Relay->run(@arguments);

Runs the relay or checks its configuration with C<--check>. The service binds
plain HTTP only; TLS belongs to its reverse proxy.

=head2 read_config

  my ( $config, $reason ) = SimpiCI::App::Relay->read_config($file);

Reads a JSON object through L<SimpiCI::Config/read>. A reason names no text of
the configuration.

=head2 check

  my ( $errors, $warnings ) = SimpiCI::App::Relay->check($config);

Returns every configuration error and unknown-key warning. Errors never repeat
a secret-file path, secret, target address or other configuration value.

=head2 endpoint_valid

True for a configured DNS name or IPv4 address and TCP/UDP port in the range
1 to 65535. IPv6 literals are intentionally not part of this small relay
configuration format.

=head2 secret_file_valid

True for a readable file containing one nonempty line. The value is not
reported in errors.

=cut
