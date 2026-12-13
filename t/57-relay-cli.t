#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;

use JSON::MaybeXS;
use Path::Tiny qw( path tempdir );

my $root = tempdir;
my $secret = $root->child('webhook-secret');
$secret->spew_utf8("webhook-secret\n");
my $config = $root->child('relay.json');
$config->spew_utf8(JSON::MaybeXS->new(canonical => 1)->encode({
  secret_file => "$secret",
  targets     => { main => '127.0.0.1:7480' },
  routes      => [{ repository => 'owner/*', refs => ['refs/heads/*'], target => 'main' }],
}));
my $program = path('bin/simpici-relay')->absolute;
my $loaded = system($^X, '-Ilib', '-MSimpiCI::App::Relay', '-e',
  q{exit(IO::Select->can('new') && exists $INC{'IO/Socket/SSL.pm'} && exists $INC{'Net/SSLeay.pm'} ? 0 : 1)});
is $loaded >> 8, 0, 'the relay loads its listener and HTTPS dependencies at startup';
my $output = qx{"$^X" -Ilib "$program" --config "$config" --check 2>&1};
is [ $? >> 8, $output ], [ 0, '' ], 'simpici-relay checks a usable separate configuration without listening';

$config->spew_utf8(JSON::MaybeXS->new(canonical => 1)->encode({
  secret_file => "$secret", targets => {}, routes => [],
}));
$output = qx{"$^X" -Ilib "$program" --config "$config" --check 2>&1};
is [ $? >> 8, $output ], [ 1,
  "simpici-relay: SimpiCI::App::Relay targets must be an object with at least one target\n"
  ."simpici-relay: SimpiCI::App::Relay routes must be a list with at least one route\n" ],
  'and reports every fixed validation error without a configuration value';

$output = qx{"$^X" -Ilib "$program" --check 2>&1};
is $? >> 8, 64, 'a relay invocation without its configuration is a usage error';
like $output, qr/\AA configuration file is required\.\nUsage:\n/,
  'and says what the invocation is missing';

done_testing;
