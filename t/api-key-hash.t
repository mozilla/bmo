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

use Bugzilla::Test::MockLocalconfig (
  urlbase            => 'http://bmo.test',
  webhook_key_secret => 'webhook-key-secret',
);
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams;
use Bugzilla::Test::Util qw(create_user issue_api_key);

use Bugzilla::Install::DB;
use Bugzilla::User::APIKey;
use Digest::SHA qw(hmac_sha256_hex sha256_hex);
use Test2::V0;
use Test::Mojo;

# API keys are stored and looked up by their SHA-256 hash. A key created by a
# pod still on the previous code, during the rolling deploy, has its text and no
# hash: it is found by its text and gets its hash then, or at the next
# checksetup.

my $user = create_user('apikey@mozilla.org', '*');
my $key  = issue_api_key('apikey@mozilla.org');
my $text = $key->api_key;
my $dbh  = Bugzilla->dbh;

is($key->api_key_hash,   sha256_hex($text),   'a new key stores its hash');
is($key->api_key_prefix, substr($text, 0, 8), 'and its first 8 characters');

is(Bugzilla::User::APIKey->new_from_key($text)->id,
  $key->id, 'found by its hash');
is(Bugzilla::User::APIKey->new_from_key(uc $text),
  undef, 'not with another capitalization');

# As the API Keys preferences create it, with no api_key.
my $created = Bugzilla::User::APIKey->create({user_id => $user->id});
like($created->api_key, qr/^\w{40}$/, 'create generates the key');
is(Bugzilla::User::APIKey->new_from_key($created->api_key)->id,
  $created->id, 'and it is found by its hash');
is(Bugzilla::User::APIKey->new_from_key(''),    undef, 'not with no text');
is(Bugzilla::User::APIKey->new_from_key(undef), undef, 'not with undef');
is(Bugzilla::User::APIKey->new_from_key(chr 0x100),
  undef, 'not with a wide character');

sub stored {
  $dbh->selectrow_array("SELECT $_[0] FROM user_api_keys WHERE id = ?",
    undef, $key->id);
}

isnt(stored('api_key'), $text, 'but not the key itself');
like(stored('api_key'), qr/^\w{40}$/, 'only another random value');
isnt(Bugzilla::User::APIKey->new($key->id)->api_key,
  $text, 'which only create returns');

sub audited {
  $dbh->selectrow_array(
    'SELECT added FROM audit_log WHERE class = ? AND object_id = ?',
    undef, 'Bugzilla::User::APIKey', $key->id);
}
is(audited(), substr($text, 0, 8), 'the audit log names the key by its prefix');

# A key with its text and no hash, as a pod on the previous code creates it.
sub forget_hash {
  $dbh->do(
    'UPDATE user_api_keys SET api_key = ?, api_key_hash = NULL,
       api_key_prefix = NULL WHERE id = ?', undef, $text, $key->id
  );
}

forget_hash();
is(Bugzilla::User::APIKey->new_from_key(uc $text),
  undef, 'without a hash, not with another capitalization');
is(stored('api_key_hash'), undef, 'which leaves the hash empty');
is(Bugzilla::User::APIKey->new_from_key($text)->id,
  $key->id, 'without a hash, found by its text');
is(stored('api_key_hash'),   sha256_hex($text),   'which stores its hash');
is(stored('api_key_prefix'), substr($text, 0, 8), 'and its prefix');

forget_hash();
$dbh->do('UPDATE audit_log SET added = ? WHERE class = ? AND object_id = ?',
  undef, $text, 'Bugzilla::User::APIKey', $key->id);
Bugzilla::Install::DB::_add_user_api_keys_hash();
is(stored('api_key_hash'),   sha256_hex($text),   'checksetup fills the hash');
is(stored('api_key_prefix'), substr($text, 0, 8), 'and the prefix');
is(audited(), substr($text, 0, 8),
  'and cuts the audit log entry to the prefix');

# A webhook key's secret is derived from its id, not stored.
is($key->webhook_secret, undef, 'another key has no webhook secret');
my $webhook_key
  = Bugzilla::User::APIKey->create({user_id => $user->id, webhook => 1});
ok($webhook_key->webhook, 'a webhook key');
is(
  $webhook_key->webhook_secret,
  hmac_sha256_hex(
    'github-webhook:' . $webhook_key->id,
    Bugzilla->localconfig->webhook_key_secret
  ),
  'has the secret derived from its id'
);
{
  local Bugzilla->localconfig->{webhook_key_secret} = '';
  like(
    dies {
      Bugzilla::User::APIKey->create({user_id => $user->id, webhook => 1})
    },
    qr/webhook keys cannot be used/,
    'no webhook key without webhook_key_secret'
  );
}

# A webhook key never authenticates REST, even by the text of its api_key
# column.
is($webhook_key->api_key_hash, undef, 'a webhook key has no hash');
is(Bugzilla::User::APIKey->new_from_key($webhook_key->api_key),
  undef, 'and is not found by its key');
my $webhook_text = $webhook_key->api_key;
$dbh->do('UPDATE user_api_keys SET api_key = ? WHERE id = ?',
  undef, $webhook_text, $webhook_key->id);
is(Bugzilla::User::APIKey->new_from_key($webhook_text),
  undef, 'nor by the text of its api_key column');

# Over the API, with the hash and without it.
my $t = Test::Mojo->new('Bugzilla::App');
$t->get_ok('/rest/whoami' => {'X-Bugzilla-API-Key' => $text})
  ->status_is(200)
  ->json_is('/id' => $user->id, 'whoami with the key');

forget_hash();
$t->get_ok("/rest/whoami?api_key=$text")
  ->status_is(200)
  ->json_is('/id' => $user->id, 'whoami with a key that has no hash');

$t->get_ok('/rest/whoami' => {'X-Bugzilla-API-Key' => uc $text})
  ->status_isnt(200)
  ->json_is('/code' => 306, 'whoami refuses another capitalization');

done_testing;
