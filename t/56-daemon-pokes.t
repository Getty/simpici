#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use Digest::SHA qw( hmac_sha256_hex );
use IO::Select;
use IO::Socket::INET;
use JSON::MaybeXS;
use Path::Tiny qw( tempdir );
use SimpiCI::App::Eventd;
use SimpiCI::App::Relay;

# Pokes wake an otherwise long per-repository schedule, but do not cause a
# storm. The daemon owns the UDP socket; this test sends it real datagrams.
my $root = tempdir;
my $probe = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1',
  LocalPort => 0,
  Proto     => 'udp',
  ReuseAddr => 1,
) or die 'cannot find a test UDP port: '.$!;
our $port = $probe->sockport;
close $probe;
our $json = JSON::MaybeXS->new(canonical => 1);
my $config = $root->child('daemon.json');
$config->spew_utf8($json->encode({
  root        => $root->child('state')->stringify,
  interval    => 3600,
  poke_listen => '127.0.0.1:'.$port,
  repositories => [{
    name          => 'owner/project',
    clone_url     => '/srv/git/project.git',
    refs          => ['refs/heads/main'],
    build_initial => JSON->false,
    interval      => 3600,
  }],
}));
my $secret = $root->child('webhook-secret');
$secret->spew_utf8("webhook-secret\n");
our $relay_config = {
  secret_file => "$secret",
  targets     => { main => '127.0.0.1:'.$port },
  routes      => [{ repository => 'owner/*', refs => ['refs/heads/*'], target => 'main' }],
};

our ( $clock, @polled, @waits, @relay_status );

{
  package Test::PokePoller;
  sub new { my ( $class, %argument ) = @_; return bless \%argument, $class }
  sub observe { push @main::polled, $main::clock; return {} }
  sub rejection { return }
  sub poll { return [] }

  package Test::PokeRunner;
  sub new { my ( $class, %argument ) = @_; return bless \%argument, $class }
  sub has_environment { 0 }

  package Test::PokeDaemon;
  our @ISA = ('SimpiCI::App::Eventd');
  sub poller_class { 'Test::PokePoller' }
  sub runner_class { 'Test::PokeRunner' }
  sub wait_until {
    my ( $class, $deadline, $socket ) = @_;
    push @main::waits, [ $deadline, defined $socket ? 1 : 0 ];
    die "enough\n" if @main::waits == 3;
    my $sender = IO::Socket::INET->new(
      PeerAddr => '127.0.0.1',
      PeerPort => $main::port,
      Proto    => 'udp',
    ) or die 'cannot create test UDP sender: '.$!;
    if (@main::waits == 1) {
      my $body = $main::json->encode({
        ref        => 'refs/heads/main',
        repository => { full_name => 'owner/project' },
      });
      for (1 .. 2) {
        my $response = SimpiCI::App::Relay->handle_delivery($main::relay_config, {
          method  => 'POST',
          headers => {
            'x-github-event'      => 'push',
            'x-hub-signature-256' => 'sha256='.Digest::SHA::hmac_sha256_hex($body, 'webhook-secret'),
          },
          body => $body,
        });
        push @main::relay_status, $response->{status};
      }
      $sender->send('{');
      $sender->send($main::json->encode({ repository => 'unknown', ref => 'refs/heads/main' }));
    } else {
      $sender->send($main::json->encode({ repository => 'owner/project', ref => 'refs/heads/main' }));
    }
    return;
  }

  package Test::BoundedPokeDaemon;
  our @ISA = ('SimpiCI::App::Eventd');
  sub poke_drain_limit { 2 }
}

package main;

my ( $died, $warnings, $waited, $polls, $relay_statuses );
{
  local ( $clock, @polled, @waits, @relay_status ) = ( 1000 );
  local $SIG{__WARN__} = sub { $warnings //= []; push $warnings->@*, @_ };
  no warnings 'redefine';
  local *SimpiCI::App::Eventd::time = sub { $clock };
  $died = dies { Test::PokeDaemon->run('--config', "$config") };
  $waited = [ @waits ];
  $polls = [ @polled ];
  $relay_statuses = [ @relay_status ];
}
is $died, "enough\n", 'the test stops the daemon after three waits';
is $relay_statuses, [ 202, 202 ],
  'signed GitHub pushes are accepted and become the duplicate UDP pokes';
is $waited, [ [4600, 1], [4600, 1], [4600, 1] ],
  'the daemon waits on its configured internal UDP socket';
is $polls, [ 1000, 1000 ],
  'the first valid poke starts an immediate poll and duplicate pokes are rate limited';
is $warnings, ["simpicid: ignored malformed or unknown poke\n"],
  'malformed and unknown pokes produce at most one fixed log line per minute';

my $bounded_socket = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1',
  LocalPort => 0,
  Proto     => 'udp',
) or die 'cannot bind bounded-drain receiver: '.$!;
my $bounded_sender = IO::Socket::INET->new(
  PeerAddr => '127.0.0.1',
  PeerPort => $bounded_socket->sockport,
  Proto    => 'udp',
) or die 'cannot create bounded-drain sender: '.$!;
my $bounded_repositories = [ map { { name => 'owner/project-'.$_ } } 1 .. 3 ];
for my $repository ($bounded_repositories->@*) {
  $bounded_sender->send($json->encode({
    repository => $repository->{name},
    ref        => 'refs/heads/main',
  }));
}
my ( %bounded_due, %bounded_pending, %bounded_polled, $bounded_warning_at );
my $bounded_warnings = warnings {
  Test::BoundedPokeDaemon->drain_pokes(
    $bounded_socket, $bounded_repositories, \%bounded_due, \%bounded_pending,
    \%bounded_polled, \$bounded_warning_at, 1000,
  );
};
is [ scalar(keys %bounded_due), $bounded_warnings ], [ 2, [] ],
  'one drain handles no more than its configured datagram budget';
ok( IO::Select->new($bounded_socket)->can_read(0),
  'a datagram beyond the budget remains queued for the next main loop' );
Test::BoundedPokeDaemon->drain_pokes(
  $bounded_socket, $bounded_repositories, \%bounded_due, \%bounded_pending,
  \%bounded_polled, \$bounded_warning_at, 1000,
);
is scalar(keys %bounded_due), 3,
  'the following drain processes the queued datagram without changing poke rate limiting';

done_testing;
