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
use lib qw(lib ../../lib ../../local/lib/perl5);

use Bugzilla;
use Bugzilla::Logging;
use Bugzilla::User;

use MIME::Base64 qw(decode_base64);
use Mojo::JSON 'true';
use QA::Util qw(get_config generate_payload_signature github_webhook_secret);
use Test::Mojo;
use Test::More;

my $config  = get_config();
my $api_key = $config->{admin_user_api_key};
my $url     = Bugzilla->localconfig->urlbase;
my $secret  = github_webhook_secret();

my $t = Test::Mojo->new();

# pull_request attributes both the attachment-created comment and the
# moved/obsoleted comment to the webhook bot account whose API key's webhook
# secret signed the request. In this test that is the github-automation account itself.
my $attribution
  = "(via GitHub webhook, authenticated as $config->{github_automation_user_login})";

# Return the text of the most recent comment on a bug.
sub last_comment_text {
  my ($bug_id) = @_;
  $t->get_ok(
    $url . "rest/bug/$bug_id/comment" => {'X-Bugzilla-API-Key' => $api_key})
    ->status_is(200);
  my $comments = $t->tx->res->json->{bugs}->{$bug_id}->{comments};
  return $comments->[-1]->{text};
}

# Create a new test bug for linking to PR
my $new_bug = {
  product     => 'Firefox',
  component   => 'General',
  summary     => 'Test GitHub PR Linking',
  type        => 'defect',
  version     => 'unspecified',
  severity    => 'blocker',
  description => 'This is a new test bug',
};

$t->post_ok(
  $url . 'rest/bug' => {'X-Bugzilla-API-Key' => $api_key} => json => $new_bug)
  ->status_is(200)->json_has('/id');

my $bug_id = $t->tx->res->json->{id};

# Not a pull request event
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, {}),
    'X-GitHub-Event'      => 'foobar'
    } => json => {}
)->status_is(400)
  ->json_like(
  '/message' => qr/The webhook event was not for a GitHub pull request/);

# Mismatching signatures
$t->post_ok($url
    . 'rest/github/pull_request'                                         =>
    {'X-Hub-Signature-256' => 'XXX', 'X-GitHub-Event' => 'pull_request'} =>
    json => {})->status_is(400)
  ->json_like('/message' =>
    qr/The webhook signature in the header did not match the expected value/);

# Invalid JSON
my $payload
  = {pull_request => {html_url => 'https://github.com/mozilla-bteam/bmo/pull/1'}
  };
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(400)
  ->json_like('/message' =>
    qr/The following errors occurred when validating input data/);

# Invalid event type
$payload = {
  action       => 'closed',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/1',
    title    => "Bug $bug_id - Test GitHub PR Linking",
    number   => 1,
  },
  repository => {full_name => 'foo/bar'}
};
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)
  ->json_like(
  '/message' => qr/The webhook sent a pull request event that was not an/);

# Invalid Bug ID
$payload = {
  action       => 'opened',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/1',
    title    => 'Bug 1000 - Test GitHub PR Linking',
    number   => 1,
  },
  repository => {full_name => 'foo/bar'}
};
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_is('/error', 1)
  ->json_like(
  '/message' => qr/The pull request title did not contain a valid bug ID/);

# https://docs.github.com/en/developers/webhooks-and-events/webhooks/webhook-events-and-payloads
$payload = {
  action       => 'opened',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/1',
    title    => "Bug $bug_id - Test GitHub PR Linking",
    number   => 1
  },
  repository => {full_name => 'foo/bar'}
};

my $good_title
  = '['
  . $payload->{repository}->{full_name} . '] '
  . $payload->{pull_request}->{title} . ' (#'
  . $payload->{pull_request}->{number} . ')';

# Post the valid GitHub event to the rest/github/pull_request API endpoint
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_has('/id');

my $attach_id = $t->tx->res->json->{id};

# Retrieve the new attachment from the bug to make sure it was created correctly
$t->get_ok(
  $url . "rest/bug/attachment/$attach_id" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)->json_is("/attachments/$attach_id/content_type",
  'text/x-github-pull-request')
  ->json_is("/attachments/$attach_id/description", $good_title)
  ->json_is("/attachments/$attach_id/file_name", 'github-foo_bar-1-url.txt');

my $attach_data = $t->tx->res->json->{attachments}->{$attach_id}->{data};
$attach_data = decode_base64($attach_data);
ok($attach_data eq 'https://github.com/mozilla-bteam/bmo/pull/1');

# The attachment-created comment must name the webhook credential so the
# identity behind the github-automation change is visible in bug history.
like(last_comment_text($bug_id), qr/\Q$attribution\E/,
  'attachment-created comment is attributed to the webhook credential');

# Bug already had the same github attachment so don't add twice
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_is('/error', 1)
  ->json_like('/message' =>
    qr/The pull request contained a bug ID that already has an attachment/);

# Create a second bug for testing attaching the same github pr but to a
# different bug. For example if someone changes the bug ID in the title
# of an existing pull request. The first attachment should be obsoleted
# after creating the second one.
$t->post_ok(
  $url . 'rest/bug' => {'X-Bugzilla-API-Key' => $api_key} => json => $new_bug)
  ->status_is(200)->json_has('/id');

my $bug_id_2 = $t->tx->res->json->{id};

# Post the valid GitHub event to the rest/github/pull_request API endpoint
$payload->{pull_request}->{title} = "Bug $bug_id_2 - Test GitHub PR Linking";
$good_title = $payload->{pull_request}->{title} . ' (#'
  . $payload->{pull_request}->{number} . ')';
$good_title
  = '['
  . $payload->{repository}->{full_name} . '] '
  . $payload->{pull_request}->{title} . ' (#'
  . $payload->{pull_request}->{number} . ')';

$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_has('/id');

my $attach_id_2 = $t->tx->res->json->{id};

# Retrieve the new attachment from the bug to make sure it was created correctly
$t->get_ok(
  $url . "rest/bug/attachment/$attach_id_2" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)->json_is("/attachments/$attach_id_2/content_type",
  'text/x-github-pull-request')
  ->json_is("/attachments/$attach_id_2/description", $good_title)
  ->json_is("/attachments/$attach_id_2/file_name", 'github-foo_bar-1-url.txt');

my $attach_data_2 = $t->tx->res->json->{attachments}->{$attach_id_2}->{data};
$attach_data_2 = decode_base64($attach_data_2);
ok($attach_data_2 eq 'https://github.com/mozilla-bteam/bmo/pull/1');

# Retrieve the old attachment from the previous bug and make sure it was obsoleted.
$t->get_ok(
  $url . "rest/bug/attachment/$attach_id" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)->json_is("/attachments/$attach_id/is_obsolete", true);

# The new bug's attachment comment and the old bug's moved/obsoleted comment
# must both carry the attribution trailer.
like(last_comment_text($bug_id_2), qr/\Q$attribution\E/,
  'attachment-created comment on the second bug is attributed');
like(last_comment_text($bug_id), qr/\Q$attribution\E/,
  'moved/obsoleted attachment comment is attributed');

# Test that ping events (when the webhook is first created) are successful
# a valid signature is also provided
# Post the valid GitHub event to the rest/github/pull_request API endpoint
$payload = {hook => {type => 'Repository'}};
$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'ping'
    } => json => $payload
)->status_is(200)->json_is('/error' => 0);

# Auto-assignment of the bug to the pull request author.
#
# The mapping comes from the nightly BigQuery sync, so run it for real here
# against the BigQuery emulator seeded in docker/bigquery/data.yaml. That
# fixture also holds rows with only one account linked, a row naming a Bugzilla
# account that does not exist, a padded duplicate, and a conflicting row for the
# disabled account created here.
my $disabled_login = 'a-former@mozilla.test';
if (!Bugzilla::User->new({name => $disabled_login})) {
  Bugzilla::User->create({
    login_name    => $disabled_login,
    cryptpassword => 'github-sync-disabled-passw0rd!',
    disabledtext  => 'Disabled for the GitHub sync test',
    disable_mail  => 1,
  });
}
ok(!Bugzilla::User->check({name => $disabled_login})->is_enabled,
  'the conflicting account is disabled');

# One manager is found through bugzilla_email in the fixture, the other only
# through the Duo username set here.
my $manager = Bugzilla::User->check({name => $config->{admin_user_login}});
my $duo_manager
  = Bugzilla::User->new({name => 'duo-manager@mozilla.test'})
  || Bugzilla::User->create({
  login_name    => 'duo-manager@mozilla.test',
  cryptpassword => 'github-sync-manager-passw0rd!',
  });
my $dbh = Bugzilla->dbh;
$dbh->do("UPDATE profiles SET mfa = 'Duo' WHERE userid = ?",
  undef, $duo_manager->id);
$dbh->do('DELETE FROM profile_mfa WHERE user_id = ?', undef, $duo_manager->id);
$dbh->do("INSERT INTO profile_mfa (user_id, name, value) VALUES (?, 'user', ?)",
  undef, $duo_manager->id, 'no-bugzilla@staff.test');

# Start with an out of date manager, which the sync must replace.
my $assignee = Bugzilla::User->check({name => $config->{editbugs_user_login}});
$dbh->do('DELETE FROM github_user_map');
$dbh->do(
  'INSERT INTO github_user_map
     (github_username, user_id, manager_email, manager_user_id, last_updated)
   VALUES (?, ?, ?, ?, NOW())', undef, 'bmo-sync-editbugs', $assignee->id,
  'old-manager@staff.test', $duo_manager->id
);

is(
  system(
    'cd /app && perl -I/app -I/app/local/lib/perl5'
      . ' extensions/BMO/bin/sync_github_users.pl --quiet --test'
  ),
  0,
  'sync_github_users.pl succeeded'
);

my $mapped = $dbh->selectall_hashref(
  'SELECT github_username, user_id, manager_email, manager_user_id
     FROM github_user_map', 'github_username'
);

is(scalar keys %{$mapped}, 2, 'rows with no Bugzilla account were skipped');
ok($mapped->{'bmo-sync-editbugs'},   'editbugs mapping imported');
ok($mapped->{'bmo-sync-canconfirm'}, 'mixed case username was lowercased');

is($mapped->{'bmo-sync-editbugs'}->{user_id},
  $assignee->id, 'editbugs mapping points at the right account');

is($mapped->{'bmo-sync-editbugs'}->{manager_email},
  'no-github@staff.test', 'an out of date manager was replaced');
is($mapped->{'bmo-sync-editbugs'}->{manager_user_id},
  $manager->id, 'manager linked through bugzilla_email');
is($mapped->{'bmo-sync-canconfirm'}->{manager_email},
  'no-bugzilla@staff.test', 'second manager imported');
is($mapped->{'bmo-sync-canconfirm'}->{manager_user_id},
  $duo_manager->id, 'manager linked through their Duo username');

$t->post_ok(
  $url . 'rest/bug' => {'X-Bugzilla-API-Key' => $api_key} => json => $new_bug)
  ->status_is(200)->json_has('/id');

my $bug_id_3 = $t->tx->res->json->{id};

$payload = {
  action       => 'opened',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/2',
    title    => "Bug $bug_id_3 - Test GitHub PR Auto Assign",
    number   => 2,
    # Mixed case on purpose: GitHub logins are case-insensitive.
    user => {login => 'BMO-Sync-EditBugs'},
  },
  repository => {full_name => 'foo/bar'}
};

$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_has('/id');

$t->get_ok($url . "rest/bug/$bug_id_3" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)
  ->json_is('/bugs/0/assigned_to' => $config->{editbugs_user_login})

  # Fresh installs name this status IN_PROGRESS; installs old enough to
  # predate the rename (production BMO) still call it ASSIGNED.
  ->json_like('/bugs/0/status' => qr/^(?:ASSIGNED|IN_PROGRESS)$/);

# GitHub's schema allows a null author, which must still be linked.
foreach my $case ([6, undef], [7, {login => undef}]) {
  my ($number, $user) = @{$case};
  $payload = {
    action       => 'opened',
    pull_request => {
      html_url => "https://github.com/mozilla-bteam/bmo/pull/$number",
      title    => "Bug $bug_id_3 - Test GitHub PR Null Author",
      number   => $number,
      user     => $user,
    },
    repository => {full_name => 'foo/bar'}
  };

  $t->post_ok(
    $url
      . 'rest/github/pull_request' => {
      'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
      'X-GitHub-Event'      => 'pull_request'
      } => json => $payload
  )->status_is(200)->json_is('/error' => 0)->json_has('/id');
}

# An author we have no mapping for must leave the bug alone.
$t->post_ok(
  $url . 'rest/bug' => {'X-Bugzilla-API-Key' => $api_key} => json => $new_bug)
  ->status_is(200)->json_has('/id');

my $bug_id_4 = $t->tx->res->json->{id};

$payload = {
  action       => 'opened',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/3',
    title    => "Bug $bug_id_4 - Test GitHub PR Auto Assign",
    number   => 3,
    user     => {login => 'someone-we-do-not-know'},
  },
  repository => {full_name => 'foo/bar'}
};

$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_has('/id');

$t->get_ok($url . "rest/bug/$bug_id_4" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)->json_is('/bugs/0/assigned_to' => 'nobody@mozilla.org');

# A bug that already has an assignee is never taken away from them.
$t->put_ok($url
    . "rest/bug/$bug_id_4" => {'X-Bugzilla-API-Key' => $api_key} => json =>
    {assigned_to => $config->{canconfirm_user_login}})->status_is(200);

$payload->{pull_request}->{html_url}
  = 'https://github.com/mozilla-bteam/bmo/pull/4';
$payload->{pull_request}->{number}     = 4;
$payload->{pull_request}->{user}->{login} = 'bmo-sync-editbugs';

$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_has('/id');

$t->get_ok($url . "rest/bug/$bug_id_4" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)
  ->json_is('/bugs/0/assigned_to' => $config->{canconfirm_user_login});

# A bug the webhook cannot see is left alone entirely. Nothing authenticates
# this route, so the check at the top of pull_request() is made as the
# logged-out user: a group-restricted bug never reaches the attachment or the
# auto-assignment code at all. _auto_assign_bug() checks the prospective
# assignee's own access as well, because being a bug's assignee grants read
# access to it and that check must not depend on this one; this route cannot
# reach it, so extensions/BMO/t/bmo/github_auto_assign.t covers it directly.
my $secret_bug = {
  product     => 'Firefox',
  component   => 'General',
  summary     => 'Test GitHub PR Auto Assign Visibility',
  type        => 'defect',
  version     => 'unspecified',
  severity    => 'blocker',
  description => 'This is a new test bug',
  groups      => ['Master'],
};

$t->post_ok($url
    . 'rest/bug' => {'X-Bugzilla-API-Key' => $api_key} => json => $secret_bug)
  ->status_is(200)->json_has('/id');

my $bug_id_5 = $t->tx->res->json->{id};

# The mapped author is in editbugs but not in Master.
$t->get_ok($url
    . "rest/bug/$bug_id_5" => {
    'X-Bugzilla-API-Key' => $config->{editbugs_user_api_key}
    })->status_is(401);

$payload = {
  action       => 'opened',
  pull_request => {
    html_url => 'https://github.com/mozilla-bteam/bmo/pull/5',
    title    => "Bug $bug_id_5 - Test GitHub PR Auto Assign Visibility",
    number   => 5,
    user     => {login => 'bmo-sync-editbugs'},
  },
  repository => {full_name => 'foo/bar'}
};

$t->post_ok(
  $url
    . 'rest/github/pull_request' => {
    'X-Hub-Signature-256' => generate_payload_signature($secret, $payload),
    'X-GitHub-Event'      => 'pull_request'
    } => json => $payload
)->status_is(200)->json_is('/error' => 1);

$t->get_ok($url . "rest/bug/$bug_id_5" => {'X-Bugzilla-API-Key' => $api_key})
  ->status_is(200)
  ->json_is('/bugs/0/assigned_to' => 'nobody@mozilla.org')
  ->json_like('/bugs/0/status' => qr/^(?:NEW|UNCONFIRMED|CONFIRMED)$/);

done_testing();
