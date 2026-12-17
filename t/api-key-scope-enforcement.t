#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# An API key can only be used on the routes its scopes give access to. Each
# route declares the scope it needs; a route that declares none needs "*".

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
use Bugzilla::Test::MockParams (usebugaliases => 1);
use Bugzilla::Test::Util qw(create_bug create_user);

use Bugzilla::Bug;
use Bugzilla::User;
use Bugzilla::User::APIKey;

use Test2::V0;
use Test::Mojo;

create_user('automation@bmo.tld', '*');
Bugzilla->set_user(Bugzilla::User->super_user);
my $bug = create_bug(
  short_desc  => 'API key scopes',
  comment     => 'A bug to read and change',
  bug_type    => 'defect',
  assigned_to => 'nobody@mozilla.org',
);
my $id   = $bug->id;
my $user = create_user('scoped@bmo.test', '*');

sub key {
  Bugzilla::User::APIKey->create({user_id => $user->id, scopes => [@_]})->api_key;
}

my $t = Test::Mojo->new('Bugzilla::App');

sub allowed {
  my ($method, $url, $key, @body) = @_;
  $t->${\"${method}_ok"}($url => {'X-Bugzilla-API-Key' => $key}, @body)
    ->status_is(200)
    ->json_hasnt('/error');
}

sub refused {
  my ($method, $url, $key, $scope, @body) = @_;
  $t->${\"${method}_ok"}($url => {'X-Bugzilla-API-Key' => $key}, @body)
    ->status_is(401)
    ->json_is('/code', 308)
    ->content_like(qr/\Q$scope\E/);
}

my $none = key();
allowed(get => '/rest/whoami', $none);
$t->json_is('/name', 'scoped@bmo.test', 'any key can use whoami');
allowed(get => '/rest/version', $none);
refused(get => "/rest/bug/$id", $none, 'bug.read');

my $read = key('bug.read');
allowed(get => "/rest/bug/$id", $read);
refused(put => "/rest/bug/$id", $read, 'bug.write', json => {summary => 'x'});
refused(get => "/rest/bug/$id/comment", $read, 'comment.read');
refused(get => '/rest/jobqueue_status', $read, 'full access',);

# A bug read leaves out what the key's scopes don't cover.
my $fields = 'include_fields=id,comments,attachments,description';
allowed(get => "/rest/bug/$id?$fields", $read);
$t->json_is('/bugs/0/id', $id);
$t->json_hasnt("/bugs/0/$_") foreach qw(comments attachments description);
allowed(get => "/rest/bug/$id?$fields", key(qw(bug.read comment.read)));
$t->json_is('/bugs/0/comments/0/text', 'A bug to read and change')
  ->json_is('/bugs/0/description',     'A bug to read and change')
  ->json_hasnt('/bugs/0/attachments');

# Commenting through a bug change needs comment.write too.
refused(
  put => "/rest/bug/$id",
  key('bug.write'), 'comment.write', json => {comment => {body => 'Hi'}}
);
allowed(
  put => "/rest/bug/$id",
  key(qw(bug.write comment.write)), json => {comment => {body => 'Hi'}}
);

my $alias = key('bug.alias');
allowed(put => "/rest/bug/$id", $alias, json => {alias => 'scoped-alias'});
is(Bugzilla::Bug->new($id)->alias, 'scoped-alias', 'bug.alias sets an alias');
refused(
  put => "/rest/bug/$id",
  $alias, 'bug.write', json => {alias => 'other-alias', summary => 'x'}
);
is(
  Bugzilla::Bug->new($id)->short_desc,
  'API key scopes',
  'but changes nothing else'
);
refused(get => "/rest/bug/$id", $alias, 'bug.read');

my $all = key('*');
allowed(put => "/rest/bug/$id", $all, json => {summary => 'Changed'});
allowed(get => '/rest/jobqueue_status', $all);

# Extension routes declare their scopes too.
refused(get => "/rest/bug_modal/edit/$id", key('comment.read'), 'bug.read');
refused(
  put => "/rest/bug_modal/update_comment_tags/$id",
  $read, 'comment.write', json => {}
);
refused(get => '/rest/prod_comp_search/frequent', $read, 'component.read');
refused(get => '/rest/component-watching',        $read, 'full access');

# When a bearer token is sent too, the API key's scopes no longer apply.
$t->app->helper('oauth' => sub { return {user_id => $user->id} });
$t->put_ok(
  "/rest/bug/$id" =>
    {'X-Bugzilla-API-Key' => $alias, Authorization => 'Bearer stub'},
  json => {summary => 'Changed with a token'}
)->status_is(200)->json_hasnt('/error');
$t->get_ok("/rest/bug/$id/comment" =>
    {'X-Bugzilla-API-Key' => $read, Authorization => 'Bearer stub'})
  ->status_is(200)
  ->json_hasnt('/error');

# A typo in a route would leave it to "*" keys only.
my %valid
  = (any => 1, map { $_->{name} => 1 } @{Bugzilla::User::APIKey->ALL_SCOPES});
my @declared;
my @routes = @{$t->app->routes->children};
while (my $route = shift @routes) {
  push @routes, @{$route->children};
  my $scopes = $route->pattern->defaults->{api_key_scope} // next;
  push @declared, ref $scopes ? @$scopes : $scopes;
}
ok(@declared > 50, 'routes declare scopes');
is([grep { !$valid{$_} } @declared], [], 'and every one exists');

# Only these /rest routes are left to "*" keys on purpose: no scope covers
# them (admin data, a user's own settings and data, MFA, webhooks signed with
# their own secret). Any other route must declare a scope.
my %full_access_only = map { $_ => 1 } (
  'GET /rest/jobqueue_status',
  'GET /rest/user/mfa/#provider/enroll',
  'POST /rest/user/mfa/verify_totp_code',
  'GET /rest/bug_user_last_visit',
  'GET /rest/bug_user_last_visit/:id',
  'POST /rest/bug_user_last_visit',
  'POST /rest/bug_user_last_visit/:id',
  'GET /rest/webhooks/list',
  'GET /rest/reminder',
  'GET /rest/reminder/:id',
  'POST /rest/reminder',
  'DELETE /rest/reminder/:id',
  'POST /rest/github/pull_request',
  'POST /rest/github/push_comment',
  'PUT /rest/bug_interest_unmark',
  'PUT /rest/mydashboard/bug_interest_unmark',
  'GET /rest/component-watching',
  'POST /rest/component-watching',
  'GET /rest/component-watching/:id',
  'DELETE /rest/component-watching/:id',
);
my @undeclared;
@routes = @{$t->app->routes->children};
while (my $route = shift @routes) {
  push @routes, @{$route->children};
  my $path = $route->to_string;
  next if @{$route->children} || $path !~ m{^/rest/};
  my $defaults = $route->pattern->defaults;
  next if $defaults->{cb} || exists $defaults->{api_key_scope};

  # Preflight requests carry no API key.
  push @undeclared,
    map {"$_ $path"} grep { $_ ne 'OPTIONS' } @{$route->methods // ['ANY']};
}
is([sort grep { !$full_access_only{$_} } @undeclared],
  [], 'every other /rest route declares a scope');

done_testing;
