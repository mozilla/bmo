#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

#####################################################
# Test for the BMO user activity REST API           #
# GET /rest/bmo/user_activity                       #
#####################################################

use 5.10.1;
use strict;
use warnings;
use lib qw(lib ../../lib ../../local/lib/perl5);

use Bugzilla;
use Mojo::URL;
use QA::Util qw(get_config random_string);
use QA::Tests qw(create_bug_fields PRIVATE_BUG_USER);
use QA::REST::Util qw(api_headers);

use Test::Mojo;
use Test::More;

my $config = get_config();
my $url    = Bugzilla->localconfig->urlbase;

my $t = Test::Mojo->new();

my $editbugs_key     = $config->{editbugs_user_api_key};
my $editbugs_login   = $config->{editbugs_user_login};
my $private_key      = $config->{PRIVATE_BUG_USER . '_user_api_key'};
my $private_login    = $config->{PRIVATE_BUG_USER . '_user_login'};
my $unprivileged_key = $config->{unprivileged_user_api_key};

sub create_bug {
  my ($api_key, %fields) = @_;
  my $bug = create_bug_fields($config);
  %$bug = (%$bug, %fields);
  $t->post_ok($url . 'rest/bug' => api_headers($api_key) => json => $bug)
    ->status_is(200);
  return $t->tx->res->json->{id};
}

sub activity {
  my ($api_key, %params) = @_;
  my $req = Mojo::URL->new($url . 'rest/bmo/user_activity');
  $req->query(%params) if %params;
  $t->get_ok($req => api_headers($api_key));
  return $t->tx->res->json;
}

sub operations_for {
  my ($json, $bug_id) = @_;
  return [grep { $_->{bug_id} == $bug_id } @{$json->{operations} || []}];
}

my $summary = 'user activity ' . random_string(16);
my $bug_id  = create_bug($editbugs_key, summary => $summary);

$t->get_ok($url
    . "rest/bug/$bug_id?include_fields=creation_time" => api_headers($editbugs_key))
  ->status_is(200);
my $from = $t->tx->res->json->{bugs}[0]{creation_time};

$t->post_ok($url
    . "rest/bug/$bug_id/comment" => api_headers($editbugs_key) =>
    json => {comment => 'a comment for the activity report'})->status_is(201);
my $comment_id = $t->tx->res->json->{id};

$t->put_ok($url
    . "rest/bug/$bug_id" => api_headers($editbugs_key) =>
    json => {summary => "$summary changed"})->status_is(200);

my $private_bug_id = create_bug(
  $private_key,
  summary          => 'private user activity ' . random_string(16),
  product          => 'QA-Selenium-TEST',
  component        => 'QA-Selenium-TEST',
  target_milestone => 'QAMilestone',
  version          => 'QAVersion',
  creator          => $private_login,
  cc               => [],
);

my $json = activity($editbugs_key, who => $editbugs_login, from => $from);
$t->status_is(200);
my $operations = operations_for($json, $bug_id);
my @changes    = map { @{$_->{changes}} } @$operations;

my ($new_bug) = grep { $_->{field_name} eq 'id' } @changes;
ok($new_bug, 'The bug creation is returned');
is($new_bug->{removed}, '(new bug)', 'Bug creation is marked as a new bug');
is($new_bug->{added}, "$summary changed",
  'Bug creation includes the current summary');

my @comments = grep { $_->{field_name} eq 'longdesc' } @changes;
is(scalar @comments,           1,           'Only the new comment is returned');
is($comments[0]->{comment_id}, $comment_id, 'The comment ID is returned');
is($comments[0]->{comment_count}, 1, 'The comment number is returned');

my ($summary_change) = grep { $_->{field_name} eq 'summary' } @changes;
ok($summary_change, 'The field change is returned with its API name');
is($summary_change->{removed}, $summary, 'Field change includes the old value');
is($summary_change->{added}, "$summary changed",
  'Field change includes the new value');

is($operations->[0]{who}, $editbugs_login, 'Operation includes who');
like($operations->[0]{when}, qr/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/,
  'Operation includes when it happened in UTC');
is($operations->[0]{bug_id}, $bug_id, 'Operation includes the bug ID');

# Several users, comma separated.
$json = activity(
  $editbugs_key,
  who  => "$editbugs_login,$private_login",
  from => $from
);
$t->status_is(200);
ok(scalar @{operations_for($json, $bug_id)},
  'Activity is returned when several users are given');

# Activity outside the range is excluded.
$json = activity($editbugs_key,
  who  => $editbugs_login,
  from => '2000-01-01T00:00:00Z',
  to   => '2000-01-02T00:00:00Z');
$t->status_is(200);
is(scalar @{operations_for($json, $bug_id)},
  0, 'Activity outside the range is not returned');

# Visibility of private bugs.
$json = activity($unprivileged_key, who => $private_login, from => $from);
$t->status_is(200);
is(scalar @{operations_for($json, $private_bug_id)},
  0, 'User without access cannot see activity on a private bug');

$json = activity($private_key, who => $private_login, from => $from);
$t->status_is(200);
ok(scalar @{operations_for($json, $private_bug_id)},
  'User who can see the private bug gets its activity');

# Errors.
activity(undef, who => $editbugs_login, from => $from);
$t->status_is(401)->json_is('/code' => 410);

activity($editbugs_key, from => $from);
$t->status_is(400)->json_is('/code' => 50);

activity($editbugs_key, who => $editbugs_login);
$t->status_is(400)->json_is('/code' => 50);

activity($editbugs_key, who => 'does-not-exist@mozilla.test', from => $from);
$t->status_is(404)->json_is('/code' => 51);

activity($editbugs_key, who => $editbugs_login, from => 'not a date');
$t->status_is(400)->json_is('/code' => 56);

activity($editbugs_key,
  who  => $editbugs_login,
  from => '2000-01-01T00:00:00Z',
  to   => '2001-01-01T00:00:00Z');
$t->status_is(400)->json_is('/code' => 59);

$t->options_ok($url . 'rest/bmo/user_activity')->status_is(200)
  ->header_is('Access-Control-Allow-Methods' => 'GET');

done_testing();
