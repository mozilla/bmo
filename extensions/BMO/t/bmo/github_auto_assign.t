#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Being a bug's assignee grants read access to it, so the GitHub pull request
# webhook must never auto-assign a bug to an account that cannot already see
# it. The webhook test in qa/t/rest_github_pull_request.t cannot reach that
# check: the route runs logged out, so a group-restricted bug is turned away
# before auto-assignment is attempted. Call _auto_assign_bug() directly
# instead, with a public bug as a control so that the restricted case cannot
# pass just because assignment is broken altogether.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);
use Test::More;

use Bugzilla;
use Bugzilla::Bug;
use Bugzilla::Component;
use Bugzilla::Constants;
use Bugzilla::Group;
use Bugzilla::Product;
use Bugzilla::User;
BEGIN { Bugzilla->extensions }

use Bugzilla::API::V1::Github;
use Bugzilla::Extension::BMO::GitHubUserMap;

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh = Bugzilla->dbh;
my $pid = $$;

my $nobody = Bugzilla::User->new({name => 'nobody@mozilla.org'});
plan skip_all => 'nobody@mozilla.org required' unless $nobody;

my ($product) = grep { @{$_->versions} } Bugzilla::Product->get_all;
plan skip_all => 'Need a product with at least one version' unless $product;

my $admin = Bugzilla::User->check({id => 1});
Bugzilla->set_user($admin);

Bugzilla->params->{github_pr_auto_assign_enabled} = 1;

###############################################################################
# Fixtures
###############################################################################

my $sec_group = Bugzilla::Group->create({
  name        => "test-github-sec-$pid",
  description => 'Temp security group for GitHub auto-assign test',
  isbuggroup  => 1,
});
$dbh->do(
  'INSERT IGNORE INTO group_control_map
     (group_id, product_id, entry, membercontrol, othercontrol, canedit)
   VALUES (?, ?, 0, 1, 0, 0)', undef, $sec_group->id, $product->id
);

# The admin needs the group to be able to file the restricted bug. Re-read it
# afterwards so the cached group list picks up the new membership.
$admin->set_groups({add => [$sec_group->name]});
$admin->update();
$admin = Bugzilla::User->new({id => $admin->id});
Bugzilla->set_user($admin);

# Deliberately not a member of $sec_group.
my $author = Bugzilla::User->new({name => "github-author-$pid\@github.test"})
  || Bugzilla::User->create({
  login_name    => "github-author-$pid\@github.test",
  realname      => 'GitHub Author',
  cryptpassword => 'github-auto-assign-passw0rd!',
  disabledtext  => '',
  disable_mail  => 1,
  });

my $github_username = "github-author-$pid";
$dbh->do(
  'INSERT INTO github_user_map (github_username, user_id, last_updated)
     VALUES (?, ?, NOW())', undef, $github_username, $author->id
);

# Owned by nobody@mozilla.org so that new bugs count as unassigned.
my $component = Bugzilla::Component->create({
  product      => $product,
  name         => "GitHubAutoAssign-$pid",
  description  => 'Temp component for GitHub auto-assign test',
  initialowner => $nobody->login,
  team_name    => 'Mozilla',
});

sub new_bug {
  my (@groups) = @_;
  return Bugzilla::Bug->create({
    short_desc   => "GitHub auto-assign - $pid",
    product      => $product->name,
    component    => $component->name,
    bug_type     => 'defect',
    bug_severity => 'normal',
    op_sys       => 'Unspecified',
    rep_platform => 'Unspecified',
    version      => $product->versions->[0]->name,
    groups       => \@groups,
  });
}

my $controller = Bugzilla::API::V1::Github->new;

###############################################################################
# Tests
###############################################################################

my $public_bug = new_bug();
ok($controller->_auto_assign_bug($public_bug, $github_username),
  'a public bug is auto-assigned');
is($public_bug->assigned_to->id, $author->id,
  'the public bug went to the pull request author');

my $secret_bug = new_bug($sec_group->name);
ok(!$author->can_see_bug($secret_bug->id),
  'the author cannot see the restricted bug');

# _auto_assign_bug() switches to ERROR_MODE_DIE while it works, so start from
# some other mode to check that it is put back on the early-exit path.
Bugzilla->error_mode(ERROR_MODE_TEST);
my $assigned = $controller->_auto_assign_bug($secret_bug, $github_username);
is(Bugzilla->error_mode, ERROR_MODE_TEST,
  'the error mode is put back afterwards');
Bugzilla->error_mode(ERROR_MODE_DIE);

ok(!$assigned, 'a bug the author cannot see is not auto-assigned');
is($secret_bug->assigned_to->id, $nobody->id,
  'the restricted bug keeps its original assignee');

# Someone taking the bug after the webhook loaded it must not be overwritten.
my $taken_bug = new_bug();
$dbh->do('UPDATE bugs SET assigned_to = ? WHERE bug_id = ?',
  undef, $admin->id, $taken_bug->id);
ok(
  !$controller->_auto_assign_bug($taken_bug, $github_username),
  'a bug assigned since it was loaded is not auto-assigned'
);
is($taken_bug->assigned_to->id,
  $nobody->id, 'the stale bug object was left alone');

# The bug is already changed when bugmail is sent, so a failure to send it must
# not fail the webhook request.
{
  no warnings 'redefine';
  my $attempts = 0;
  local *Bugzilla::Bug::send_changes = sub { $attempts++; die "mail is down\n" };
  Bugzilla->error_mode(ERROR_MODE_TEST);
  ok(eval { $controller->_send_assignment_mail($public_bug, {}); 1 },
    'a bugmail failure is not fatal');
  is($attempts, 1, 'sending bugmail was attempted');
  is(Bugzilla->error_mode, ERROR_MODE_TEST,
    'the error mode is put back after a bugmail failure');
  Bugzilla->error_mode(ERROR_MODE_DIE);
}

$dbh->do('DELETE FROM github_user_map WHERE github_username = ?',
  undef, $github_username);

done_testing;
