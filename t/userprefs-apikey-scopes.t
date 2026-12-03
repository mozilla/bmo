#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# The API Keys preferences create a key with the scopes ticked, and list the
# scopes of each key.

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

use Bugzilla::Test::MockLocalconfig (urlbase => 'http://bmo.test');
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams (mail_delivery_method => 'None');
use Bugzilla::Test::Util qw(create_user);

use Bugzilla;
use Bugzilla::App ();
use Bugzilla::Token qw(hash_login_cookie);
use Bugzilla::User::APIKey;
use Bugzilla::Util qw(generate_random_password);

use Test2::V0;
use Test::Mojo;

my $dbh  = Bugzilla->dbh;
my $user = create_user('prefs-scopes@bmo.test', '*');

my $cookie = generate_random_password(16);
$dbh->do(
  'INSERT INTO logincookies (cookie, userid, lastused) VALUES (?, ?, NOW())',
  undef, hash_login_cookie($cookie), $user->id);
my $login
  = {Cookie => "Bugzilla_login=${\$user->id}; Bugzilla_logincookie=$cookie"};

my $t = Test::Mojo->new('Bugzilla::App');

# Creates a key with these scopes ticked, and returns it.
sub create_key {
  my (@scopes) = @_;
  $t->get_ok('/userprefs.cgi?tab=apikey' => $login)
    ->status_is(200)
    ->element_exists('input[name="new_scope"][value="bug.read"]',
    'the scopes can be ticked');
  my ($token) = $t->tx->res->body =~ /name="token" value="([^"]+)"/;

  $t->post_ok(
    '/userprefs.cgi' => $login,
    form             => {
      tab             => 'apikey',
      dosave          => 1,
      token           => $token,
      new_key         => 1,
      new_description => "scopes: @scopes",
      new_scope       => \@scopes,
    }
  )->status_is(200)->content_like(qr/Your new API key is/);

  my $id
    = $dbh->selectrow_array('SELECT MAX(id) FROM user_api_keys WHERE user_id = ?',
    undef, $user->id);
  return Bugzilla::User::APIKey->new($id);
}

my $key = create_key(qw(bug.read bug.alias));
is($key->scopes, [qw(bug.read bug.alias)], 'the key has the scopes ticked');
$t->content_like(qr/bug\.read, bug\.alias/, 'and the page lists them');

is(create_key()->scopes, [], 'a key with none ticked has no scope');

done_testing;
