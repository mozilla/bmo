#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# The API Keys preferences create a key with the scopes ticked, and list the
# scopes of each key, also when the user confirms the creation with MFA.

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

use Auth::GoogleAuth;
use Bugzilla;
use Bugzilla::App ();
use Bugzilla::MFA;
use Bugzilla::Token qw(hash_login_cookie);
use Bugzilla::User::APIKey;
use Bugzilla::Util qw(generate_random_password);

use Test2::V0;
use Test::Mojo;

# MFA properties and the data of the verification token are stored with
# MySQL's ON DUPLICATE KEY UPDATE, which the SQLite test database does not
# support (see t/app-user-mfa.t), so keep them in hashes instead.
my (%props, %token_data);
my $mfa_mock = mock 'Bugzilla::MFA' => (
  override => [
    property_get         => sub { $props{$_[0]->{user}->id}{$_[1]} },
    property_set         => sub { $props{$_[0]->{user}->id}{$_[1]} = $_[2] },
    property_delete      => sub { delete $props{$_[0]->{user}->id}{$_[1]} },
    set_token_extra_data => sub { $token_data{$_[0]} = $_[1] },
    get_token_extra_data => sub { $token_data{$_[0]} },
  ]
);

my $dbh = Bugzilla->dbh;

# Logs a new user in, and returns the user and its Cookie header.
sub login {
  my ($email) = @_;
  my $user   = create_user($email, '*');
  my $cookie = generate_random_password(16);
  $dbh->do(
    'INSERT INTO logincookies (cookie, userid, lastused) VALUES (?, ?, NOW())',
    undef, hash_login_cookie($cookie), $user->id);
  return ($user, "Bugzilla_login=${\$user->id}; Bugzilla_logincookie=$cookie");
}

# Every account is created before the first request (see t/app-user-whoami.t).
my ($user,     $cookie)     = login('prefs-scopes@bmo.test');
my ($mfa_user, $mfa_cookie) = login('prefs-scopes-mfa@bmo.test');
Bugzilla->set_user(Bugzilla::User->super_user);
$mfa_user->set_mfa('TOTP');
$mfa_user->update();
Bugzilla->set_user(Bugzilla::User->new);
my $secret = 'abcdefghijklmnop';
$props{$mfa_user->id} = {secret => $secret};

my $t = Test::Mojo->new('Bugzilla::App');

# Posts the creation of a key with these scopes ticked.
sub post_key {
  my (@scopes) = @_;
  my $login = {Cookie => $cookie};
  $t->get_ok('/userprefs.cgi?tab=apikey' => $login)
    ->status_is(200)
    ->element_exists('input[name="new_scope"][value="bug.read"]',
    'the scopes can be ticked');
  my ($token) = $t->tx->res->body =~ /name="token" value="([^"]+)"/;

  return $t->post_ok(
    '/userprefs.cgi' => $login,
    form             => {
      tab             => 'apikey',
      dosave          => 1,
      token           => $token,
      new_key         => 1,
      new_description => "scopes: @scopes",
      new_scope       => \@scopes,
    }
  );
}

# Creates a key with these scopes ticked, and returns it.
sub create_key {
  post_key(@_)->status_is(200)->content_like(qr/Your new API key is/);
  return last_key($user);
}

sub last_key {
  my ($owner) = @_;
  my $id
    = $dbh->selectrow_array('SELECT MAX(id) FROM user_api_keys WHERE user_id = ?',
    undef, $owner->id) // return undef;
  return Bugzilla::User::APIKey->new($id);
}

my $key = create_key(qw(bug.read bug.alias));
is($key->scopes, [qw(bug.read bug.alias)], 'the key has the scopes ticked');
$t->content_like(qr/bug\.read, bug\.alias/, 'and the page lists them');

my $before = last_key($user)->id;
post_key()->content_like(qr/Select at least one scope/,
  'a key needs at least one scope');
is(last_key($user)->id, $before, 'and none is created without one');
$t->get_ok('/userprefs.cgi?tab=apikey' => {Cookie => $cookie})
  ->element_exists('#new_scope_all[checked]', 'full access is ticked first');

is(create_key(qw(* bug.read))->scopes,
  ['*'], 'full access needs no other scope');
$t->content_like(qr/Full access/, 'and the page says it');

# With MFA, the scopes wait in the verification token until the code is given.
my $login = {Cookie => $mfa_cookie};
$t->get_ok('/userprefs.cgi?tab=apikey' => $login)->status_is(200);
my ($token) = $t->tx->res->body =~ /name="token" value="([^"]+)"/;
$t->post_ok(
  '/userprefs.cgi' => $login,
  form             => {
    tab             => 'apikey',
    dosave          => 1,
    token           => $token,
    new_key         => 1,
    new_description => 'mfa',
    new_scope       => [qw(comment.read comment.write)],
  }
)->status_is(200)->content_like(qr/requires verification/);
my ($mfa_token) = $t->tx->res->body =~ /data-token="([^"]+)"/;
ok($mfa_token, 'the user is asked for a code');
is(last_key($mfa_user), undef, 'and no key is created yet');

$t->post_ok(
  '/userprefs.cgi' =>
    {Cookie => "$mfa_cookie; mfa_verification_token=$mfa_token"},
  form => {tab => 'apikey', code => Auth::GoogleAuth->new({secret => $secret})->code}
)->status_is(200)->content_like(qr/Your new API key is/);
is(
  last_key($mfa_user)->scopes,
  [qw(comment.read comment.write)],
  'the key created after the code has the scopes ticked'
);

done_testing;
