#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# can_see_bug keeps working after the database connection is replaced. A
# long-running process (send-request-nags.pl) keeps User objects across a
# reconnect, so nothing on them may hold on to the old connection.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);
use Test::More;

use Bugzilla;
use Bugzilla::Constants;
use Bugzilla::Test::Util qw(create_bug);
BEGIN { Bugzilla->extensions }

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh  = Bugzilla->dbh;
my $user = Bugzilla::User->check({id => 1});
Bugzilla->set_user($user);

my @bugs = map {
  create_bug(
    short_desc  => "visible_bugs reconnect $_",
    bug_type    => 'defect',
    comment     => 'visible_bugs reconnect',
    assigned_to => 'nobody@mozilla.org',
  )
} 1 .. 2;

ok($user->can_see_bug($bugs[0]->id), 'can see a bug before the reconnect');
my $old_dbi = $dbh->dbh;

# Have the server drop the connection, as MySQL does after wait_timeout. A
# client-side disconnect would not do: DBD::mysql reopens such a handle.
my $killer = DBI->connect($dbh->dsn, $dbh->user, $dbh->pass, {RaiseError => 1});
$killer->do('KILL ?', undef, $old_dbi->selectrow_array('SELECT CONNECTION_ID()'));
$killer->disconnect;

# Bugzilla::DB re-checks its handle every DBH_CHECK_INTERVAL seconds; skip the wait.
delete Bugzilla->request_cache->{bz_db_checked_dbh};
isnt($dbh->dbh, $old_dbi, 'Bugzilla::DB reconnected with a new handle');

# A bug not checked yet, so it is not answered from _visible_bugs_cache.
ok(eval { $user->can_see_bug($bugs[1]->id) },
  'can still see a bug after the reconnect')
  or diag $@;

done_testing;
