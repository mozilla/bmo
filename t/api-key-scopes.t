#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.
use strict;
use warnings;
use 5.10.1;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla::Test::MockLocalconfig (urlbase => 'http://bmo.test');
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams;
use Bugzilla::Test::Util qw(create_user);

use Bugzilla::Install::DB;
use Bugzilla::User::APIKey;
use Mojo::JSON qw(encode_json);
use Test2::V0;

my $user  = create_user('scopes@mozilla.org', '*');
my $dbh   = Bugzilla->dbh;
my $class = 'Bugzilla::User::APIKey';

sub key { $class->create({user_id => $user->id, @_}) }

my $none = key();
is($none->scopes, [], 'a new key has no scope');
ok(!$none->has_scope('bug.read'), 'so it has not bug.read');

my $some = key(scopes => [qw(bug.read bug.alias bug.read)]);
is($class->new($some->id)->scopes,
  [qw(bug.read bug.alias)], 'scopes are stored once each');
ok($some->has_scope('bug.alias'),  'has a scope it was given');
ok(!$some->has_scope('bug.write'), 'not one it was not');

my $all = key(scopes => ['*']);
ok($all->has_scope('bug.write'), '"*" has every scope');

ok(length(encode_json([map { $_->{name} } @{$class->ALL_SCOPES}])) <= 1024,
  'all the scopes fit in the column');

# A key inserted without scopes, as a pod on the previous code does, and the
# keys from before the column, get "*".
$dbh->do(
  q{INSERT INTO user_api_keys (user_id, api_key, creation_ts)
    VALUES (?, 'legacy-key', '2026-01-01 00:00:00')}, undef, $user->id
);
my ($legacy)
  = $dbh->selectrow_array(
  q{SELECT id FROM user_api_keys WHERE api_key = 'legacy-key'});
is($class->new($legacy)->scopes, ['*'],
  'a key inserted without scopes has "*"');

$dbh->bz_drop_column('user_api_keys', 'scopes');
Bugzilla::Install::DB->can('_add_user_api_keys_scopes')->();
is($class->new($_->id)->scopes, ['*'], 'checksetup gives existing keys "*"')
  foreach $none, $some;
Bugzilla::Install::DB->can('_add_user_api_keys_scopes')->();
pass('and runs again without error');

# Last: a refused key leaves its transaction open, which no schema change
# can run in.
like(
  dies { key(scopes => ['bug.delete']) },
  qr/not an API key scope/,
  'an unknown scope is refused'
);
like(dies { key(scopes => [undef]) }, qr/not an API key scope/, 'so is undef');

done_testing;
