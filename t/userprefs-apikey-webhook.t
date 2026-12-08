#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# The API Keys preferences offer a member of github-webhook-bot to create a
# webhook key only while webhook_key_secret is set: without it, creating one
# fails.

use strict;
use warnings;
use 5.10.1;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

# Before any Bugzilla module: see t/buglist-series-idor.t.
use CGI::Compile;

use Bugzilla::Test::MockLocalconfig (
  urlbase            => 'http://bmo.test',
  webhook_key_secret => 'webhook-key-secret',
);
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams;
use Bugzilla::Test::Util qw(create_user);

use Bugzilla;
use Bugzilla::App ();
use Bugzilla::Constants;
use Bugzilla::Group;
use Bugzilla::Token qw(hash_login_cookie);
use Bugzilla::Util qw(generate_random_password);

use Test2::V0;
use Test::Mojo;

my $dbh = Bugzilla->dbh;
my $bot = create_user('webhook-bot@bmo.test', '*');
$dbh->do(
  'INSERT INTO user_group_map (user_id, group_id, isbless, grant_type)
   VALUES (?, ?, 0, ?)', undef, $bot->id,
  Bugzilla::Group->new({name => 'github-webhook-bot'})->id, GRANT_DIRECT
);
my $cookie = generate_random_password(16);
$dbh->do(
  'INSERT INTO logincookies (cookie, userid, lastused) VALUES (?, ?, NOW())',
  undef, hash_login_cookie($cookie), $bot->id);
my $login
  = {Cookie => "Bugzilla_login=${\$bot->id}; Bugzilla_logincookie=$cookie"};

my $t = Test::Mojo->new('Bugzilla::App');

$t->get_ok('/userprefs.cgi?tab=apikey' => $login)
  ->status_is(200)
  ->element_exists('input[name="new_key_webhook"]',
  'a webhook bot can create a webhook key');

{
  local Bugzilla->localconfig->{webhook_key_secret} = '';
  $t->get_ok('/userprefs.cgi?tab=apikey' => $login)
    ->status_is(200)
    ->element_exists_not('input[name="new_key_webhook"]',
    'but not without webhook_key_secret');
}

done_testing;
