requires 'Digest::SHA';
requires 'File::Which';
requires 'HTTP::Tiny';
requires 'IO::Socket::SSL';
requires 'JSON::MaybeXS';
requires 'Moo';
requires 'namespace::autoclean';
requires 'Net::SSLeay';
requires 'Path::Tiny';
requires 'Pod::Usage';
requires 'Types::Common::Numeric';
requires 'Types::Standard';

on test => sub {
  requires 'Test2::V0';
};
