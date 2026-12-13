#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use Digest::SHA qw( hmac_sha256_hex );
use IO::Socket::INET;
use JSON::MaybeXS;
use Path::Tiny qw( tempdir );
use POSIX qw( WNOHANG );
use Time::HiRes qw( sleep time );
use SimpiCI::App::Relay;

# The public reader has one deadline for the request, fixed header and body
# caps, and closes a connection after its one response. A test subclass keeps
# the slow-input case quick without making the production deadline configurable.
{
  package Test::Relay;
  our @ISA = ('SimpiCI::App::Relay');
  sub read_deadline { 1 }
}

my $root = tempdir;
my $secret = $root->child('webhook-secret');
$secret->spew_utf8("webhook-secret\n");
my $config = {
  secret_file => "$secret",
  targets     => { main => '127.0.0.1:7480' },
  routes      => [{ repository => 'owner/*', refs => ['refs/heads/*'], target => 'main' }],
};

my %children;
END {
  local $?;
  for my $pid (keys %children) {
    kill 'KILL', $pid;
    waitpid($pid, 0);
  }
}

sub server {
  my $listener = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 1,
    ReuseAddr => 1,
  ) or die 'cannot bind HTTP listener: '.$!;
  my $pid = fork;
  die 'cannot fork HTTP listener: '.$! unless defined $pid;
  unless ($pid) {
    my $connection = $listener->accept or exit 97;
    Test::Relay->serve_connection($config, $connection);
    exit 0;
  }
  $children{$pid} = 1;
  my $client = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1',
    PeerPort => $listener->sockport,
    Proto    => 'tcp',
  ) or die 'cannot connect HTTP client: '.$!;
  $client->autoflush(1);
  return ( $client, $pid );
}

sub response {
  my ( $send ) = @_;
  my ( $client, $pid ) = server();
  $send->($client);
  my $text = '';
  my $deadline = time + 3;
  while (time < $deadline) {
    my $read = sysread($client, my $chunk, 8192);
    last unless $read;
    $text .= $chunk;
  }
  close $client;
  waitpid($pid, 0);
  delete $children{$pid};
  return $text;
}

my $ping_body = '{}';
my $ping = join "\r\n",
  'POST / HTTP/1.1',
  'Host: relay.test',
  'Content-Length: '.length($ping_body),
  'X-GitHub-Event: ping',
  'X-GitHub-Delivery: test-delivery',
  'X-Hub-Signature-256: sha256='.hmac_sha256_hex($ping_body, 'webhook-secret'),
  '',
  $ping_body;
like response(sub { print { $_[0] } $ping }), qr/\AHTTP\/1\.1 200 OK\r\n/,
  'a complete verified request receives a fixed HTTP response';

my $get = join "\r\n",
  'GET / HTTP/1.1',
  'Host: relay.test',
  '',
  '';
like response(sub { print { $_[0] } $get }), qr/\AHTTP\/1\.1 405 Method Not Allowed\r\n/,
  'a request with another method is refused at the POST-only boundary';

my $oversized = join "\r\n",
  'POST / HTTP/1.1',
  'Host: relay.test',
  'Content-Length: '.(1024 * 1024 + 1),
  '',
  '';
like response(sub { print { $_[0] } $oversized }), qr/\AHTTP\/1\.1 413 Payload Too Large\r\n/,
  'a body declared beyond the fixed cap is refused before it is read';

my $slow_headers = response(sub {
  my ( $client ) = @_;
  print {$client} "POST / HTTP/1.1\r\nHost: relay.test";
  sleep 1.2;
});
like $slow_headers, qr/\AHTTP\/1\.1 408 Request Timeout\r\n/,
  'an incomplete header block times out instead of becoming a malformed request';

my $started = time;
my $slow = response(sub {
  my ( $client ) = @_;
  print {$client} join '',
    "POST / HTTP/1.1\r\n",
    "Host: relay.test\r\n",
    "Content-Length: 2\r\n",
    "\r\n",
    'x';
  sleep 1.2;
});
like $slow, qr/\AHTTP\/1\.1 408 Request Timeout\r\n/,
  'a request that does not finish before the deadline is bounded';
ok time - $started < 3, 'the slow request does not keep a connection beyond its deadline';

pipe(my $closed_reader, my $broken_writer) or die 'cannot create broken response pipe: '.$!;
close $closed_reader;
$broken_writer->autoflush(1);
my $write_died = dies {
  local $SIG{PIPE} = sub { die "SIGPIPE\n" };
  Test::Relay->_write_http_response($broken_writer, { status => 202, body => 'accepted' });
};
is $write_died, undef, 'a client that closed before the response does not end the relay';
close $broken_writer;

done_testing;
