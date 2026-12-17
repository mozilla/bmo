#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# PhabBugz's bug_start_of_update hook: when a public bug that already has
# revisions attached is made private, the component's triage owner is CC'd
# (if they are in mozilla-employee-confidential), the same as when the feed
# daemon first attaches a revision to a private bug.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);
use FindBin;
use lib "$FindBin::Bin/lib";

use Bugzilla;
BEGIN { Bugzilla->extensions }

use Test::More;

use Bugzilla::Constants;
use Bugzilla::Extension::PhabBugz::Util qw(create_revision_attachment);
use Bugzilla::Group;
use Bugzilla::Product;
use PhabTest::Conduit qw(:all);
use PhabTest::Env;
use PhabTest::Fixtures qw(:all);

my $confidential
  = Bugzilla::Group->new({name => 'mozilla-employee-confidential'});
plan skip_all => 'mozilla-employee-confidential group required'
  if !$confidential;

my $env     = PhabTest::Env->new;
my $conduit = $env->conduit;
my $dbh     = Bugzilla->dbh;

my $author      = $env->bmo_user('author');
my $author_phab = $env->link_user($author);
my $owner       = $env->bmo_user('triage-owner');
$env->add_to_group($owner, $confidential);

my ($timestamp) = $dbh->selectrow_array('SELECT NOW()');

# Every bug from $env->bug is in Firefox :: General, so point its triage
# owner at our user for this file.
$env->set_triage_owner($owner->login);

# Two bug groups the admin can add to Firefox bugs.
my $product = Bugzilla::Product->new({name => 'Firefox'});
my @groups  = map { $env->bug_group($_) } qw(made-private second);
foreach my $group (@groups) {
  $dbh->do(
    'INSERT INTO group_control_map
       (group_id, product_id, entry, membercontrol, othercontrol, canedit)
     VALUES (?, ?, 0, ?, ?, 0)', undef, $group->id, $product->id,
    CONTROLMAPSHOWN, CONTROLMAPSHOWN
  );
  $env->add_to_group($env->admin, $group);
}
$env->on_teardown(sub {
  $dbh->do('DELETE FROM group_control_map WHERE group_id IN (?, ?)',
    undef, map { $_->id } @groups);
});

# Reload the admin so the new group memberships are seen.
my $restore_user
  = Bugzilla->set_user(Bugzilla::User->new($env->admin->id), scope_guard => 1);

sub bug_with_revision {
  my (%args)   = @_;
  my $bug      = $env->bug(%args);
  my $revision = $conduit->load_revision(
    revision_obj(bug_id => $bug->id, author_phid => $author_phab->{phid}));
  create_revision_attachment($bug, $revision, $timestamp, $author);
  $bug->update($timestamp);
  return Bugzilla::Bug->new($bug->id);
}

sub add_group {
  my ($bug, $group) = @_;
  $bug->add_group($group);
  $bug->update;
}

# A public bug with a revision made private CC's the triage owner
{
  my $bug = bug_with_revision();
  add_group($bug, $groups[0]);
  ok($env->is_cc($bug, $owner),
    'triage owner CC\'d when the bug is made private');
}

# A public bug with no revisions is left to the feed daemon
{
  my $bug = $env->bug;
  add_group($bug, $groups[0]);
  ok(!$env->is_cc($bug, $owner),
    'triage owner not CC\'d on a bug with no revision');
}

# A bug that was already private is not CC'd again on a later group change,
# so removing themselves from the CC list sticks
{
  my $bug = bug_with_revision(groups => [$groups[0]]);
  add_group($bug, $groups[1]);
  ok(!$env->is_cc($bug, $owner),
    'triage owner not CC\'d on an already private bug');
}

# A triage owner outside mozilla-employee-confidential is not CC'd
{
  my $outsider = $env->bmo_user('triage-outsider');
  $env->set_triage_owner($outsider->login);
  my $bug = bug_with_revision();
  add_group($bug, $groups[0]);
  ok(!$env->is_cc($bug, $outsider), 'non-confidential triage owner not CC\'d');
}

undef $restore_user;
$env->finish;
done_testing;
