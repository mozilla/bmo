#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.
use 5.10.1;
use strict;
use warnings;
use lib qw( . lib local/lib/perl5 );
use Test::More;

use Bugzilla;
use Bugzilla::Constants;
use Bugzilla::Test::Util qw(create_user);
BEGIN { Bugzilla->extensions }

use ok 'Bugzilla::Extension::BMO::GitHubUserMap';

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

# This runs against the real MySQL database rather than MockDB because the
# collision handling below depends on the database collation, which SQLite
# does not share. sync_mappings() owns the whole table, so start from empty.
Bugzilla->dbh->do('DELETE FROM github_user_map');

my $class = 'Bugzilla::Extension::BMO::GitHubUserMap';
my $alice = create_user('alice@github.test', 'github-user-map-passw0rd!');
my $bob   = create_user('bob@github.test',   'github-user-map-passw0rd!');

# A first sync is all inserts.
my $stats
  = $class->sync_mappings({
  alice => {user_id => $alice->id}, bob => {user_id => $bob->id}
  });
is($stats->{added},     2, 'both mappings added');
is($stats->{updated},   0, 'nothing updated on first sync');
is($stats->{removed},   0, 'nothing removed on first sync');
is($stats->{unchanged}, 0, 'nothing unchanged on first sync');

is($class->get_user('alice')->id, $alice->id, 'alice resolves');
is($class->get_user('bob')->id,   $bob->id,   'bob resolves');

# GitHub logins are case-insensitive at both ends.
is($class->get_user('ALICE')->id, $alice->id, 'lookup ignores case');
is($class->get_user('nobody-here'), undef, 'unknown username returns undef');
is($class->get_user(''),            undef, 'empty username returns undef');
is($class->get_user(undef),         undef, 'undef username returns undef');

# Re-running with identical data must not churn the table.
$stats
  = $class->sync_mappings({
  Alice => {user_id => $alice->id}, bob => {user_id => $bob->id}
  });
is($stats->{unchanged}, 2, 'a case-only change counts as unchanged');
is($stats->{added} + $stats->{updated} + $stats->{removed},
  0, 'no writes for an unchanged sync');

# Repointing one username and dropping another.
$stats = $class->sync_mappings({alice => {user_id => $bob->id}});
is($stats->{updated}, 1, 'alice repointed');
is($stats->{removed}, 1, 'bob dropped');
is($class->get_user('alice')->id, $bob->id, 'alice now resolves to bob');
is($class->get_user('bob'), undef, 'bob no longer resolves');

# A dry run reports the same counts but leaves the table alone.
$stats = $class->sync_mappings({bob => {user_id => $bob->id}}, {dry_run => 1});
is($stats->{added},   1, 'dry run reports the insert');
is($stats->{removed}, 1, 'dry run reports the delete');
is($class->get_user('bob'), undef, 'dry run did not insert');
is($class->get_user('alice')->id, $bob->id, 'dry run did not delete');

# Disabled accounts stay in the table but must not be handed out, so that
# re-enabling an account takes effect without waiting for the next sync.
# Bugzilla::User is memcached and a raw UPDATE bypasses the invalidation that
# $user->update would do, so drop the cached copy by hand.
sub set_enabled {
  my ($user, $enabled) = @_;
  Bugzilla->dbh->do('UPDATE profiles SET is_enabled = ? WHERE userid = ?',
    undef, $enabled, $user->id);
  Bugzilla->memcached->clear({table => 'profiles', id => $user->id});
  Bugzilla->clear_request_cache();
}

set_enabled($bob, 0);
is($class->get_user('alice'), undef, 'disabled account is not returned');

set_enabled($bob, 1);
is($class->get_user('alice')->id, $bob->id, 're-enabled account is returned');

# Rows written before usernames were normalised can differ only in case. The
# unique index is on the raw column, so whether two such rows can coexist is
# up to the database collation; only check the collapsing where they can.
$class->sync_mappings({alice => {user_id => $alice->id}});
my $collided = eval {
  Bugzilla->dbh->do(
    'INSERT INTO github_user_map (github_username, user_id, last_updated)
       VALUES (?, ?, NOW())', undef, 'Alice', $bob->id
  );
  1;
};

if ($collided) {
  $stats = $class->sync_mappings({alice => {user_id => $alice->id}});
  is($stats->{removed},   1, 'the case-only duplicate was deleted');
  is($stats->{unchanged}, 1, 'the oldest of the colliding rows survived');
  is(Bugzilla->dbh->selectrow_array('SELECT COUNT(*) FROM github_user_map'),
    1, 'only one row is left');
  is($class->get_user('alice')->id, $alice->id, 'alice still resolves');
}
else {
  ok(1, 'database rejects case-only duplicates, nothing to collapse');
}

# A legacy row stored in mixed case with nothing colliding with it must be
# lowercased, or get_user() would never find it on a case-sensitive database.
Bugzilla->dbh->do('DELETE FROM github_user_map');
Bugzilla->dbh->do(
  'INSERT INTO github_user_map (github_username, user_id, last_updated)
     VALUES (?, ?, NOW())', undef, 'Alice', $alice->id
);
$stats = $class->sync_mappings({alice => {user_id => $alice->id}});
is($stats->{updated}, 1, 'a mixed-case legacy row counts as updated');
is(
  Bugzilla->dbh->selectrow_array('SELECT github_username FROM github_user_map'),
  'alice', 'the legacy row was lowercased'
);

$stats = $class->sync_mappings({alice => {user_id => $alice->id}});
is($stats->{unchanged}, 1, 'the lowercased row is left alone next time');

# A manager is recorded, and any later change to it is picked up.
sub manager_row {
  return Bugzilla->dbh->selectrow_arrayref(
    'SELECT manager_email, manager_user_id FROM github_user_map
      WHERE github_username = ?', undef, 'alice'
  );
}

my $carol = create_user('carol@github.test', 'github-user-map-passw0rd!');
foreach my $case (
  ['manager added',              'bob@ldap.test',   $bob->id],
  ['manager changed',            'carol@ldap.test', $carol->id],
  ['manager lost their account', 'carol@ldap.test', undef],
  ['manager gained an account',  'carol@ldap.test', $carol->id],
  ['new manager has no account', 'dave@ldap.test',  undef],
  ['manager removed',            undef,             undef],
  )
{
  my ($name, $email, $user_id) = @{$case};
  my $mappings = {
    alice => {
      user_id         => $alice->id,
      manager_email   => $email,
      manager_user_id => $user_id,
    }
  };

  my $before = manager_row();
  $stats = $class->sync_mappings($mappings, {dry_run => 1});
  is($stats->{updated}, 1, "$name: dry run reports the update");
  is_deeply(manager_row(), $before, "$name: dry run did not write");

  $stats = $class->sync_mappings($mappings);
  is($stats->{updated}, 1, "$name: counts as updated");
  is_deeply(manager_row(), [$email, $user_id], "$name: stored");

  $stats = $class->sync_mappings($mappings);
  is($stats->{unchanged}, 1, "$name: unchanged next time");
}

# Managers are matched to accounts by their Duo username.
sub set_duo {
  my ($user, $mfa, $ldap_email) = @_;
  my $dbh = Bugzilla->dbh;
  $dbh->do('UPDATE profiles SET mfa = ? WHERE userid = ?', undef, $mfa,
    $user->id);
  $dbh->do("DELETE FROM profile_mfa WHERE user_id = ? AND name = 'user'",
    undef, $user->id);
  $dbh->do("INSERT INTO profile_mfa (user_id, name, value) VALUES (?, 'user', ?)",
    undef, $user->id, $ldap_email);
}

is($class->get_user_by_ldap_email('boss@ldap.test'),
  undef, 'unknown LDAP address returns undef');

set_duo($bob, 'Duo', 'Boss@ldap.test');
is($class->get_user_by_ldap_email('boss@LDAP.test')->id,
  $bob->id, 'LDAP address resolves, ignoring case');

set_duo($carol, 'Duo', 'boss@ldap.test');
is($class->get_user_by_ldap_email('boss@ldap.test'),
  undef, 'an address shared by two accounts returns undef');

set_duo($carol, 'TOTP', 'boss@ldap.test');
is($class->get_user_by_ldap_email('boss@ldap.test')->id,
  $bob->id, 'an account no longer using Duo is ignored');

set_enabled($bob, 0);
is($class->get_user_by_ldap_email('boss@ldap.test'),
  undef, 'a disabled account is ignored');
set_enabled($bob, 1);

# Sanitized dumps must not say who owns which GitHub account. Call the hook
# directly: running it for every extension would wipe unrelated tables.
{
  open my $stdout, '>', \my $output or die $!;
  my $old_stdout = select $stdout;
  Bugzilla::Extension::BMO->db_sanitize();
  select $old_stdout;
}
is(Bugzilla->dbh->selectrow_array('SELECT COUNT(*) FROM github_user_map'),
  0, 'db_sanitize clears the mapping');

done_testing;
