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
use Bugzilla::Test::MockParams (
  usebugaliases       => 1,
  edit_comments_group => 'editbugs'
);
use Bugzilla::Test::Util qw(create_bug create_user);

use Bugzilla::Bug;
use Bugzilla::Constants;
use Bugzilla::Config qw(SetParam write_params);
use Bugzilla::Group;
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
my $id            = $bug->id;
my $user          = create_user('scoped@bmo.test',  '*');
my $pulsebot_user = create_user('pulsebot@bmo.tld', '*');

# Can edit comments and see the members of editbugs.
my $editor = create_user('editor@bmo.test', '*');
my $group  = Bugzilla::Group->new({name => 'editbugs'});
Bugzilla->dbh->do(
  'INSERT INTO user_group_map (user_id, group_id, isbless, grant_type)
   VALUES (?, ?, ?, ?)', undef, $editor->id, $group->id, $_, GRANT_DIRECT
) foreach 0, 1;

sub key {
  Bugzilla::User::APIKey->create({user_id => $user->id, scopes => [@_]})->api_key;
}

sub editor_key {
  Bugzilla::User::APIKey->create({user_id => $editor->id, scopes => [@_]})
    ->api_key;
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

# Some endpoints do more than the scope of their route covers.
my $attach_url = "/rest/bug/$id/attachment";
my %attach     = (
  data         => 'aGk=',
  file_name    => 'a.txt',
  summary      => 'A file',
  content_type => 'text/plain',
);
my $attach = key('attachment.write');
$t->post_ok($attach_url => {'X-Bugzilla-API-Key' => $attach}, json => \%attach)
  ->status_is(201);
my ($attach_id) = keys %{$t->tx->res->json('/attachments')};

foreach my $request ([post => $attach_url],
  [put => "/rest/bug/attachment/$attach_id"])
{
  my ($method, $url) = @$request;
  refused($method, $url, $attach, 'comment.write',
    json => {%attach, comment => 'Hi'});
  refused($method, $url, $attach, 'bug.write',
    json => {%attach, bug_flags => [{name => 'needinfo', status => '?'}]});
}
allowed(
  put => "/rest/bug/attachment/$attach_id",
  key(qw(attachment.write comment.write)), json => {comment => 'Hi'}
);

my $write           = key('bug.write');
my $first           = Bugzilla::Bug->new($id)->comments->[0]->id;
my @comment_changes = (
  {comment_is_private => {$first => \1}},
  {commentprivacy     => {$first => \1}},
  {comment_tags       => ['spam']},
);
refused(put => "/rest/bug/$id", $write, 'comment.write', json => $_)
  foreach @comment_changes;
refused(post => "/rest/invalid_bug_helper/close/$id", $write, 'comment.write');

my $pulsebot = Bugzilla::User::APIKey->create(
  {user_id => $pulsebot_user->id, scopes => ['bug.write']})->api_key;
@comment_changes = ({comment => {body => 'Hi'}}, {comment_tags => ['uplift']});
refused(
  put => '/rest/pulsebot/bug',
  $pulsebot, 'comment.write', json => {ids => [$id], %$_}
) foreach @comment_changes;

my $pull_requests = "/rest/githubpr/bug_pull_requests/$id";
refused(get => $pull_requests, $read, 'attachment.read');
SetParam('phabricator_enabled', 1);
write_params();
refused(get => "/rest/phabbugz/bug_revisions/$id", $read, 'attachment.read');
SetParam('phabricator_enabled', 0);
write_params();

my $edit = {"edit_comment_textarea_$first" => 'Rewritten'};
refused(
  put => "/rest/bug/$id",
  editor_key('bug.write'), 'comment.write', json => $edit
);
isnt(Bugzilla::Bug->new($id)->comments->[0]->body,
  'Rewritten', 'the comment is not edited');
allowed(
  put => "/rest/bug/$id",
  editor_key(qw(bug.write comment.write)), json => $edit
);
is(Bugzilla::Bug->new($id)->comments->[0]->body,
  'Rewritten', 'comment.write allows it');

my $members = '/rest/group/editbugs?membership=1';
allowed(get => '/rest/group/editbugs', editor_key('group.read'));
refused(get => $members, editor_key('group.read'), 'user.read');
allowed(get => $members, editor_key(qw(group.read user.read)));
$t->json_has('/groups/0/membership/0/name');

my $product = key('product.read');
refused(get => "/rest/review/suggestions$_?bug_id=$id", $product, 'bug.read')
  foreach '', '/Firefox';

my $comments = key(qw(bug.read comment.read));
my $changes
  = "/rest/mydashboard/run_last_changes?bug_id=$id&changeddate_api=2000-01-01";
allowed(get => $changes, $read);
$t->json_hasnt('/results/0/last_changes/comment_html');
allowed(get => $changes, $comments);
$t->json_has('/results/0/last_changes/comment_html');

Bugzilla->dbh->do('UPDATE profiles SET last_seen_date = ?', undef,
  '2001-01-01');
my $last_seen
  = '/rest/search/assignee_last_seen?days=1&include_fields=comments,description';
allowed(get => $last_seen, $read);
$t->json_is('/result/0/id', $id);
$t->json_hasnt("/result/0/$_") foreach qw(comments description);
allowed(get => $last_seen, $comments);
$t->json_has("/result/0/$_") foreach qw(comments description);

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
  next if $defaults->{cb} || defined $defaults->{api_key_scope};

  # Preflight requests carry no API key.
  push @undeclared,
    map {"$_ $path"} grep { $_ ne 'OPTIONS' } @{$route->methods // ['ANY']};
}
is([sort grep { !$full_access_only{$_} } @undeclared],
  [], 'every other /rest route declares a scope');

done_testing;
