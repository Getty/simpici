#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use Digest::SHA qw( hmac_sha256_hex );
use IO::Select;
use IO::Socket::INET;
use JSON::MaybeXS;
use Path::Tiny qw( tempdir );

my $loaded = eval { require SimpiCI::App::Relay; 1 };
ok $loaded, 'the relay application loads' or diag $@;

my $root = tempdir;

{
  package Test::HTTP;
  our ( @responses, @calls );
  sub new { my ( $class, %arguments ) = @_; push @calls, { new => \%arguments }; return bless {}, $class }
  sub request { my ( $self, @arguments ) = @_; push @calls, { request => \@arguments }; return shift @responses }

  package Test::EventRelay;
  our @ISA = ('SimpiCI::App::Relay');
  sub http_class { 'Test::HTTP' }
  sub github_api_base { 'https://api.example.test' }
  sub send_poke {
    push @main::event_pokes, { $_[1]->%* };
    return shift @main::event_poke_results if @main::event_poke_results;
    return 1;
  }
}

package main;
our ( @event_pokes, @event_poke_results );
my $secret = $root->child('webhook-secret');
$secret->spew_utf8("webhook-secret\n");
my $token = $root->child('github-token');
$token->spew_utf8("github-token\n");
{
  my $reads = 0;
  my ( $rotated, $died );
  no warnings 'redefine';
  local *Path::Tiny::slurp_raw = sub {
    return "rotating-secret\n" if ++$reads == 1;
    die "secret changed between reads\n";
  };
  $died = dies { $rotated = SimpiCI::App::Relay->secret_from_file("$secret") };
  is [ $died, $rotated, $reads ], [ undef, 'rotating-secret', 1 ],
    'a request reads its secret file once so atomic rotation cannot split validation from use';
}
my $valid = {
  listen      => '127.0.0.1:8080',
  secret_file => "$secret",
  targets     => { main => '127.0.0.1:7480', ocp => '127.0.0.1:7481' },
  routes      => [
    { repository => 'owner/lab', refs => ['refs/heads/lab/*'], target => 'ocp', as => 'ocp/lab' },
    { repository => 'owner/*', refs => ['refs/heads/*'], target => 'main' },
  ],
  events      => [{ account => 'owner', kind => 'users', interval => 300 }],
  token_file  => "$token",
};

is( [ SimpiCI::App::Relay->check($valid) ], [ [], [] ],
  'a relay configuration validates its secret, targets, routes and Events fallback' );
my $anonymous = { $valid->%* };
delete $anonymous->{token_file};
is( [ SimpiCI::App::Relay->check($anonymous) ], [ [], [] ],
  'the Events fallback may use the public API without a token' );
@Test::HTTP::responses = ({ status => 304, headers => {}, content => '' });
@Test::HTTP::calls = ();
my $anonymous_state = {};
is( Test::EventRelay->poll_events($anonymous, $anonymous_state, 1000), [],
  'an anonymous Events poll is made normally' );
ok !exists $Test::HTTP::calls[0]{new}{default_headers},
  'the anonymous Events client sends no Authorization header';
is $anonymous_state->{"users\0owner"}{due}, 1300,
  'the anonymous poll keeps its configured interval';
my $missing_token_config = { $valid->%*, token_file => $root->child('rotated-away-token')->stringify };
my $missing_token_state = {};
@Test::HTTP::calls = ();
is( Test::EventRelay->poll_events($missing_token_config, $missing_token_state, 1000),
  ["simpici-relay: cannot read Events token\n"],
  'a token that disappeared at runtime gets one fixed failure line' );
is $missing_token_state->{"users\0owner"}{due}, 1300,
  'and schedules the next Events attempt instead of sleeping indefinitely';
is \@Test::HTTP::calls, [], 'no Events request is attempted without the configured token';

my $multi_account = {
  $valid->%*,
  events => [
    { account => 'owner', kind => 'users', interval => 300 },
    { account => 'example-org', kind => 'orgs', interval => 300 },
  ],
};
my $multi_state = {};
@Test::HTTP::responses = (
  { status => 304, headers => {}, content => '' },
  { status => 304, headers => {}, content => '' },
);
@Test::HTTP::calls = ();
is( Test::EventRelay->poll_events($multi_account, $multi_state, 1000), [],
  'one due Events account is polled without an error' );
is scalar(grep { exists $_->{request} } @Test::HTTP::calls), 1,
  'one relay main-loop iteration starts at most one Events request';
is( Test::EventRelay->events_wait($multi_account, $multi_state, 1000), 0,
  'an unpolled due account lets the main loop check the webhook listener immediately' );
is( Test::EventRelay->poll_events($multi_account, $multi_state, 1000), [],
  'the following main-loop iteration polls the next due account' );
is [ map { $_->{request}[1] } grep { exists $_->{request} } @Test::HTTP::calls ], [
  'https://api.example.test/users/owner/events',
  'https://api.example.test/orgs/example-org/events',
], 'due accounts are polled in configured order across main-loop iterations';

my $invalid = { $valid->%*, routes => [{ repository => 'owner/lab', refs => ['refs/heads/main'], target => 'unknown' }],
  token_file => $root->child('missing-token')->stringify };
is( [ SimpiCI::App::Relay->check($invalid) ], [[
  'SimpiCI::App::Relay routes[0] target must name a target',
  'SimpiCI::App::Relay token_file must name a readable one-line token file',
], []], 'invalid route and Events authorization are rejected without values' );
my $bad_targets = {
  secret_file => "$secret",
  targets     => [],
  routes      => [{ repository => 'owner/*', refs => ['refs/heads/*'], target => 'main' }],
};
my $bad_targets_result;
ok lives { $bad_targets_result = [ SimpiCI::App::Relay->check($bad_targets) ] },
  'a malformed targets value does not abort configuration checking';
is $bad_targets_result, [[
  'SimpiCI::App::Relay targets must be an object with at least one target',
  'SimpiCI::App::Relay routes[0] target must name a target',
], []], 'and reports both fixed target and route errors';
my $empty_alias = {
  $valid->%*,
  routes => [{ repository => 'owner/*', refs => ['refs/heads/*'], target => 'main', as => '' }],
};
is( [ SimpiCI::App::Relay->check($empty_alias) ], [[
  'SimpiCI::App::Relay routes[0] as must be a nonempty line of text',
], []], 'a route alias must name a configured simpicid repository entry' );

my $config = $root->child('relay.json');
$config->spew_utf8(JSON::MaybeXS->new(canonical => 1)->encode($valid));
is( [ SimpiCI::App::Relay->read_config($config) ], [ $valid ],
  'reads the dedicated JSON configuration' );

my $lab_route = SimpiCI::App::Relay->route($valid, 'owner/lab', 'refs/heads/lab/topic');
is $lab_route, {
  target     => 'ocp',
  address    => '127.0.0.1:7481',
  repository => 'ocp/lab',
  ref        => 'refs/heads/lab/topic',
}, 'the first matching repository and ref route wins';
is( SimpiCI::App::Relay->route($valid, 'owner/other', 'refs/heads/main'), {
  target     => 'main',
  address    => '127.0.0.1:7480',
  repository => 'owner/other',
  ref        => 'refs/heads/main',
}, 'the following wildcard route keeps the repository name' );
ok( !defined(SimpiCI::App::Relay->route($valid, 'owner/lab', 'refs/tags/v1')),
  'a route does not match a ref outside its configured patterns' );

my $udp = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1',
  LocalPort => 0,
  Proto     => 'udp',
  ReuseAddr => 1,
) or die 'cannot bind test UDP receiver: '.$!;
my $poke = { $lab_route->%*, address => '127.0.0.1:'.$udp->sockport };
ok( SimpiCI::App::Relay->send_poke($poke), 'a matching route sends one UDP poke' );
my $ready = IO::Select->new($udp)->can_read(1);
ok $ready, 'the UDP receiver gets a bounded datagram' or diag 'no datagram received';
my $datagram = '';
recv($udp, $datagram, 512, 0) if $ready;
is( JSON::MaybeXS->new->decode($datagram), {
  repository => 'ocp/lab', ref => 'refs/heads/lab/topic',
}, 'the poke has only the repository entry name and ref' );
ok length($datagram) <= 512, 'the poke stays below the datagram cap';

my $rejected = SimpiCI::App::Relay->handle_delivery($valid, {
  method  => 'POST',
  headers => { 'x-github-delivery' => 'delivery-1', 'x-github-event' => 'push',
    'x-hub-signature-256' => 'sha256'.('0' x 64) },
  body    => 'this is not JSON',
});
is [ $rejected->@{qw( status body )} ], [ 401, 'unauthorized' ],
  'a bad signature is refused before its body is decoded';
is $rejected->{log}, "simpici-relay: rejected delivery delivery-1\n",
  'the failed signature log names only a well-formed delivery id';
unlike $rejected->{log}, qr/JSON|signature|this is not JSON/, 'the failure log does not disclose payload details';
for my $delivery (undef, "bad\ndelivery") {
  my $without_id = SimpiCI::App::Relay->handle_delivery($valid, {
    method  => 'POST',
    headers => {
      defined $delivery ? ( 'x-github-delivery' => $delivery ) : (),
      'x-github-event'      => 'push',
      'x-hub-signature-256' => 'sha256='.('0' x 64),
    },
    body => 'unsigned-content',
  });
  is $without_id->{log}, "simpici-relay: rejected delivery\n",
    'a failed signature without a safe delivery id still gets a fixed log line';
  unlike $without_id->{log}, qr/unsigned|bad|signature/,
    'the generic signature failure line includes no request content';
}

my $incomplete_body = JSON::MaybeXS->new(canonical => 1)->encode({
  repository => { full_name => 'owner/lab' },
});
my $incomplete_push;
my $incomplete_warnings = warnings {
  $incomplete_push = SimpiCI::App::Relay->handle_delivery($valid, {
    method  => 'POST',
    headers => {
      'x-github-event'      => 'push',
      'x-hub-signature-256' => 'sha256='.hmac_sha256_hex($incomplete_body, 'webhook-secret'),
    },
    body => $incomplete_body,
  });
};
is [ $incomplete_push->@{qw( status body )} ], [ 202, 'accepted' ],
  'a verified push without a routable ref is ignored';
is $incomplete_warnings, [], 'and writes no untrusted parser warning to the service log';

my $ping_body = '{}';
my $ping = SimpiCI::App::Relay->handle_delivery($valid, {
  method  => 'POST',
  headers => {
    'x-github-delivery'     => 'delivery-2',
    'x-github-event'        => 'ping',
    'x-hub-signature-256'   => 'sha256='.hmac_sha256_hex($ping_body, 'webhook-secret'),
  },
  body => $ping_body,
});
is [ $ping->@{qw( status body log )} ], [ 200, 'ok', undef ], 'a verified ping gets the fixed success response';

my $delivery_udp = IO::Socket::INET->new(
  LocalAddr => '127.0.0.1',
  LocalPort => 0,
  Proto     => 'udp',
  ReuseAddr => 1,
) or die 'cannot bind delivery UDP receiver: '.$!;
my $delivery_config = { $valid->%*, targets => { $valid->{targets}->%*,
  ocp => '127.0.0.1:'.$delivery_udp->sockport } };
my $push_body = JSON::MaybeXS->new(canonical => 1)->encode({
  ref        => 'refs/heads/lab/topic',
  repository => { full_name => 'owner/lab' },
});
my $push = SimpiCI::App::Relay->handle_delivery($delivery_config, {
  method  => 'POST',
  headers => {
    'x-github-delivery'     => 'delivery-3',
    'x-github-event'        => 'push',
    'x-hub-signature-256'   => 'sha256='.hmac_sha256_hex($push_body, 'webhook-secret'),
  },
  body => $push_body,
});
is [ $push->@{qw( status body log )} ], [ 202, 'accepted', undef ], 'a verified push is accepted';
$ready = IO::Select->new($delivery_udp)->can_read(1);
ok $ready, 'and sends a poke to its routed daemon' or diag 'no routed delivery received';
$datagram = '';
recv($delivery_udp, $datagram, 512, 0) if $ready;
is( JSON::MaybeXS->new->decode($datagram), {
  repository => 'ocp/lab', ref => 'refs/heads/lab/topic',
}, 'the webhook push uses the same route as a direct poke' );

my $events_state = {};
@Test::HTTP::responses = ({
  status  => 200,
  headers => { etag => '"events-1"', 'x-poll-interval' => 600 },
  content => JSON::MaybeXS->new(canonical => 1)->encode([
    { id => 'event-1', type => 'PushEvent', repo => { name => 'owner/lab' },
      payload => { ref => 'refs/heads/lab/topic' } },
    { id => 'event-ignored', type => 'WatchEvent', repo => { name => 'owner/lab' }, payload => {} },
  ]),
});
@Test::HTTP::calls = ();
@event_pokes = ();
is( Test::EventRelay->poll_events($valid, $events_state, 1000), [],
  'a GitHub Events API page is polled without a relay error' );
is \@event_pokes, [{
  target     => 'ocp',
  address    => '127.0.0.1:7481',
  repository => 'ocp/lab',
  ref        => 'refs/heads/lab/topic',
}], 'a PushEvent recovers a delivery that the webhook did not send';
is $events_state->{"users\0owner"}{etag}, '"events-1"', 'the Events response ETag stays in memory';
is $events_state->{"users\0owner"}{due}, 1600, 'X-Poll-Interval raises the next Events poll interval';
is $Test::HTTP::calls[1]{request}, [ 'GET', 'https://api.example.test/users/owner/events', {
  headers => { accept => 'application/vnd.github+json' },
}], 'the user Events endpoint is requested without a previously known ETag';
is $Test::HTTP::calls[0]{new}{verify_SSL}, 1, 'the Events client verifies HTTPS certificates';

@Test::HTTP::responses = ({ status => 304, headers => { 'x-poll-interval' => 60 }, content => '' });
is( Test::EventRelay->poll_events($valid, $events_state, 1600), [],
  'a conditional Events request that finds no changes is accepted' );
is $Test::HTTP::calls[-1]{request}[2]{headers}, {
  accept          => 'application/vnd.github+json',
  'if-none-match' => '"events-1"',
}, 'the next request sends If-None-Match with the saved ETag';
is $events_state->{"users\0owner"}{due}, 1900, 'the configured interval remains the lower bound after 304';
is \@event_pokes, [{
  target     => 'ocp',
  address    => '127.0.0.1:7481',
  repository => 'ocp/lab',
  ref        => 'refs/heads/lab/topic',
}], 'seen event ids prevent a later page from repoking the same push';

@Test::HTTP::responses = ({
  status  => 200,
  headers => { etag => '"events-2"', 'x-poll-interval' => 60 },
  content => JSON::MaybeXS->new(canonical => 1)->encode([
    { id => 'event-1', type => 'PushEvent', repo => { name => 'owner/lab' },
      payload => { ref => 'refs/heads/lab/topic' } },
  ]),
});
is( Test::EventRelay->poll_events($valid, $events_state, 1900), [],
  'a later Events page can repeat an event id' );
is \@event_pokes, [{
  target     => 'ocp',
  address    => '127.0.0.1:7481',
  repository => 'ocp/lab',
  ref        => 'refs/heads/lab/topic',
}], 'but an in-memory id prevents a second fallback poke';

my $recovery_page = JSON::MaybeXS->new(canonical => 1)->encode([{
  id      => 'event-recovery',
  type    => 'PushEvent',
  repo    => { name => 'owner/lab' },
  payload => { ref => 'refs/heads/lab/topic' },
}]);
my $recovery_state = {};
@Test::HTTP::responses = ({
  status => 200, headers => { etag => '"invalid-page"' }, content => '{',
});
@Test::HTTP::calls = ();
@event_pokes = ();
is( Test::EventRelay->poll_events($valid, $recovery_state, 2000),
  ["simpici-relay: Events API returned invalid response\n"],
  'an invalid Events page is reported with a fixed line' );
ok !exists $recovery_state->{"users\0owner"}{etag},
  'its ETag is not accepted before the page is decoded';
@Test::HTTP::responses = ({ status => 200, headers => {}, content => $recovery_page });
is( Test::EventRelay->poll_events($valid, $recovery_state, 2300), [],
  'the next poll can recover the same page' );
is $Test::HTTP::calls[-1]{request}[2]{headers}, { accept => 'application/vnd.github+json' },
  'and does not condition that retry on the rejected ETag';
is scalar(@event_pokes), 1, 'the recovered page sends its poke';

my $send_retry_state = {};
@Test::HTTP::responses = (
  { status => 200, headers => {}, content => $recovery_page },
  { status => 200, headers => {}, content => $recovery_page },
);
@event_pokes = ();
@event_poke_results = ( 0, 1 );
is( Test::EventRelay->poll_events($valid, $send_retry_state, 3000),
  ["simpici-relay: could not send poke\n"],
  'a failed Events poke is reported with a fixed line' );
ok !exists $send_retry_state->{"users\0owner"}{seen}{'event-recovery'},
  'a failed poke does not consume the event id';
is( Test::EventRelay->poll_events($valid, $send_retry_state, 3300), [],
  'the repeated Events page retries the poke' );
is scalar(@event_pokes), 2, 'the event was attempted once more after the transport recovered';

my $ignored_page = sub {
  return JSON::MaybeXS->new(canonical => 1)->encode([
    map { { id => $_, type => 'WatchEvent', repo => { name => 'owner/lab' }, payload => {} } } @_
  ]);
};
my $bounded_seen_state = {};
@Test::HTTP::responses = (
  { status => 200, headers => {}, content => $ignored_page->('old', 'overlap') },
  { status => 200, headers => {}, content => $ignored_page->('overlap', 'middle') },
  { status => 200, headers => {}, content => $ignored_page->('middle', 'new') },
);
is( Test::EventRelay->poll_events($valid, $bounded_seen_state, 4000), [],
  'the first ignored Events page is accepted' );
is( Test::EventRelay->poll_events($valid, $bounded_seen_state, 4300), [],
  'an overlapping ignored Events page is accepted' );
is( Test::EventRelay->poll_events($valid, $bounded_seen_state, 4600), [],
  'the following ignored Events page is accepted' );
is [ sort keys $bounded_seen_state->{"users\0owner"}{seen}->%* ], [qw( middle new overlap )],
  'per-account event deduplication retains only the current and previous page';

done_testing;
