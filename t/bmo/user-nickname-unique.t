#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2089200: "no nickname" is stored as NULL rather than '', so the
# database can enforce unique nicknames with a UNIQUE index.
# Bug 2103680: the nickname is its own field, no longer read from the real name.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);
use Test::More;

use Bugzilla;
use Bugzilla::Constants;
use Bugzilla::Test::Util qw(create_user);
BEGIN { Bugzilla->extensions }

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh = Bugzilla->dbh;
Bugzilla->set_user(Bugzilla::User->check({id => 1}));

sub stored_nickname {
  my ($user) = @_;
  my ($nick)
    = $dbh->selectrow_array('SELECT nickname FROM profiles WHERE userid = ?',
    undef, $user->id);
  return $nick;
}

is($dbh->bz_index_info('profiles', 'profiles_nickname_idx')->{TYPE},
  'UNIQUE', 'profiles_nickname_idx is UNIQUE');

my ($empty)
  = $dbh->selectrow_array("SELECT COUNT(*) FROM profiles WHERE nickname = ''");
is($empty, 0, "no profile stores '' as its nickname");

# The test DB is shared and not reset between runs, so the nickname is
# unique to this run and the users are reset to no nickname at the end.
my $run   = time . $$;
my $nick  = "nickuniq$run";
my $alice = create_user('nickname-unique-alice@mozilla.example', '*');
my $bob   = create_user('nickname-unique-bob@mozilla.example',   '*');

foreach my $user ($alice, $bob) {
  $user->set_name('No Nick');
  $user->update();
}
is(stored_nickname($alice), undef, 'a user without a nickname stores NULL');
is(stored_nickname($bob), undef,
  'a second user without a nickname also stores NULL');
is($alice->nick, 'nickname-unique-alice',
  'nick() still falls back to the login when nickname is NULL');

my $new = create_user("nickname-unique-new-$run\@mozilla.example",
  '*', realname => 'Brand New');
is(stored_nickname($new), undef,
  'a new user without a nickname is created with NULL');

$alice->set_name("Alice [:$nick]");
$alice->update();
is(stored_nickname($alice), undef,
  'a [:nick] in the real name no longer sets the nickname');

$alice->set_nick($nick);
$alice->update();
is(stored_nickname($alice), $nick, 'set_nick stores the nickname');

$alice->set_name('Alice Renamed');
$alice->update();
is(stored_nickname($alice), $nick, 'changing the real name keeps the nickname');

foreach my $search ($nick, "$nick*") {
  my @ids = map { $_->id } @{Bugzilla::User::match($search)};
  is_deeply(\@ids, [$alice->id], "match('$search') finds the user by nickname");
}

ok(!eval { $bob->set_nick(uc $nick); 1 },
  'a nickname already in use, in any case, is refused');
like($@, qr/already used by another account/,
  '... with the nickname taken error');

foreach my $bad ('has space', 'trailing.', 'pipe|', '@at', ':colon') {
  ok(!eval { $bob->set_nick($bad); 1 }, "'$bad' is refused");
  like($@, qr/is not valid/, '... with the invalid nickname error');
}
ok(eval { $bob->set_nick('o.k_n|ck-2'); 1 },
  'a nickname using every allowed character is accepted')
  or diag $@;

# "0" is a valid nickname even though Perl treats it as false.
$bob->set_nick('0');
$bob->update();
is(Bugzilla::User->new($bob->id)->nick, '0', 'nick() returns the nickname 0');
$bob->set_nick(undef);
$bob->update();

ok(
  !eval {
    create_user("nickname-unique-dup-$run\@mozilla.example",
      '*', nickname => $nick);
    1;
  },
  'create refuses a nickname already in use'
);
like($@, qr/already used by another account/,
  '... with the nickname taken error');

# create's transaction is left open: Bugzilla::Error skips rollback in eval.
$dbh->bz_rollback_transaction() if $dbh->bz_in_transaction();

my $created = create_user("nickname-unique-created-$run\@mozilla.example",
  '*', nickname => "  nickcreated$run  ");
is(stored_nickname($created), "nickcreated$run",
  'create stores the trimmed nickname');

ok(
  !eval {
    $dbh->do('UPDATE profiles SET nickname = ? WHERE userid = ?',
      undef, $nick, $bob->id);
    1;
  },
  'the database rejects a duplicate nickname'
);

# A concurrent save can pass _check_nickname's taken check before the other
# commits. Simulate losing that race: the saves must still succeed, falling
# back to no nickname instead of dying on the duplicate key.
$bob->{nickname} = $nick;
ok(eval { $bob->update(); 1 }, 'losing the race on update does not die')
  or diag $@;
is(stored_nickname($bob), undef, 'the update falls back to NULL');
is($bob->{nickname}, undef, 'the object matches what was stored');

my $raced;
{
  no warnings 'redefine';
  local *Bugzilla::User::_check_nickname = sub { $_[1] };
  $raced = eval {
    create_user("nickname-unique-raced-$run\@mozilla.example",
      '*', nickname => $nick);
  };
}
ok($raced, 'losing the race on create does not die') or diag $@;
is(stored_nickname($raced), undef, 'the create falls back to NULL')
  if $raced;
is(stored_nickname($alice), $nick, 'the winner keeps the nickname');

my ($audit) = $dbh->selectrow_array(
  "SELECT COUNT(*) FROM audit_log WHERE class = 'Bugzilla::User'
     AND object_id = ? AND field = 'nickname'", undef, $alice->id
);
ok($audit, 'nickname changes are still audit logged');

# Saving a user who already has a nickname takes a different path through
# _update_nickname than a first assignment, so cover changing and clearing one.
my $renamed = "nickrenamed$run";
$alice->set_nick($renamed);
my $changes = eval { $alice->update() };
ok($changes, 'changing an existing nickname does not die') or diag $@;
is(stored_nickname($alice), $renamed, 'the changed nickname is stored');
is_deeply(
  $changes->{nickname},
  [$nick, $renamed],
  'the nickname change is reported in the changes hash'
);

$alice->set_nick('');
$changes = eval { $alice->update() };
ok($changes, 'clearing an existing nickname does not die') or diag $@;
is(stored_nickname($alice), undef, 'the cleared nickname is stored as NULL');
is_deeply(
  $changes->{nickname},
  [$renamed, undef],
  'the cleared nickname is reported in the changes hash'
);

my @cleanup = map { $_->id } grep {defined} $alice, $bob, $new, $raced,
  $created;
$dbh->do(
  'UPDATE profiles SET nickname = NULL WHERE userid IN ('
    . join(',', ('?') x @cleanup) . ')',
  undef, @cleanup
);

done_testing;
