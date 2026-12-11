#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

use 5.10.1;
use strict;
use warnings;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use List::Util qw(first);
use Test::More;
use Test::Mojo;

use Bugzilla;
BEGIN { Bugzilla->extensions }
use Bugzilla::Bug;
use Bugzilla::Constants;
use Bugzilla::Group;
use Bugzilla::Product;
use Bugzilla::User;
use Bugzilla::Test::Util qw(issue_api_key);
use Bugzilla::Extension::Signalboard::TrackedComponent;

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh    = Bugzilla->dbh;
my $suffix = "signalboard-$$";
my $admin  = Bugzilla::User->check({id => 1});
Bugzilla->set_user($admin);

my $writer_group = Bugzilla->params->{signalboard_group};
plan skip_all => 'The signalboard_group param is empty' unless $writer_group;

# Never untrack a component here: its tracking and runs may be real data.
my ($product, $component, $other_component);
foreach my $candidate (Bugzilla::Product->get_all) {
  next
    unless $candidate->is_active
    && @{$candidate->components} >= 2
    && @{$candidate->versions}
    && $admin->can_enter_product($candidate);
  my $untracked = first {
    !Bugzilla::Extension::Signalboard::TrackedComponent->for_component($_)
  } @{$candidate->components};
  next unless $untracked;
  ($product, $component) = ($candidate, $untracked);
  ($other_component)
    = grep { $_->id != $untracked->id } @{$candidate->components};
  last;
}
plan skip_all => 'Need a product with two components, one untracked'
  unless $product;

###############################################################################
# Fixtures
###############################################################################

sub new_user {
  my ($name) = @_;
  return Bugzilla::User->create({
    login_name    => "$suffix-$name\@bmo.tld",
    cryptpassword => '*',
    disabledtext  => '',
    disable_mail  => 1,
  });
}

sub add_to_group {
  my ($user, $group) = @_;
  $dbh->do(
    'INSERT INTO user_group_map (user_id, group_id, isbless, grant_type)
     VALUES (?, ?, 0, ?)', undef, $user->id, $group->id, GRANT_DIRECT
  );
}

my $writer = new_user('writer');
my $reader = new_user('reader');

# editbugs, the default signalboard_group, matches every login by regexp.
$dbh->do('DELETE FROM user_group_map WHERE user_id = ? AND grant_type = ?',
  undef, $reader->id, GRANT_REGEXP);
add_to_group($writer, Bugzilla::Group->check({name => $writer_group}));

my $secret = Bugzilla::Group->create({
  name        => "$suffix-secret",
  description => 'Temporary group for the Signalboard API test',
  isbuggroup  => 1,
});
Bugzilla->memcached->clear_all();

my @created_bugs;

sub new_bug {
  my ($severity, $in_component) = @_;
  my $bug = Bugzilla::Bug->create({
    short_desc   => "Signalboard $severity bug $suffix",
    product      => $product->name,
    component    => ($in_component // $component)->name,
    bug_type     => 'defect',
    bug_severity => $severity,
    op_sys       => 'Unspecified',
    rep_platform => 'Unspecified',
    version      => $product->versions->[0]->name,
  });
  push @created_bugs, $bug;
  return $bug->id;
}

sub make_private {
  my ($bug_id) = @_;
  $dbh->do('INSERT INTO bug_group_map (bug_id, group_id) VALUES (?, ?)',
    undef, $bug_id, $secret->id);
}

sub make_public {
  my ($bug_id) = @_;
  $dbh->do('DELETE FROM bug_group_map WHERE bug_id = ? AND group_id = ?',
    undef, $bug_id, $secret->id);
}

my $s1_open   = new_bug('S1');
my $s1_closed = new_bug('S1');
my $s2_open   = new_bug('S2');
my $s4_open   = new_bug('S4');
my $na_open   = new_bug('N/A');
my $private   = new_bug('S1');
my $elsewhere = new_bug('S1', $other_component);

plan skip_all => 'New bugs in this product are not public'
  if @{Bugzilla::Bug->new($s1_open)->groups_in};

make_private($private);
my $closing = Bugzilla::Bug->new($s1_closed);
$closing->set_bug_status('RESOLVED', {resolution => 'FIXED'});
$closing->update();

my %auth = map {
  $_->[0] => {'X-Bugzilla-API-Key' => issue_api_key($_->[1]->login)->api_key}
} ([writer => $writer], [reader => $reader]);
my $t = Test::Mojo->new('Bugzilla::App');

###############################################################################
# Tracking a component
###############################################################################

my $track = {product => $product->name, component => $component->name};

$t->post_ok('/rest/signalboard/component' => json => $track)
  ->status_is(401)
  ->json_is('/error' => 1, 'tracking needs a login');
$t->post_ok('/rest/signalboard/component' => $auth{reader} => json => $track)
  ->json_is('/error' => 1)
  ->json_like(
  '/message' => qr/Signalboard components and runs/,
  'tracking needs signalboard_group'
  );

$t->post_ok('/rest/signalboard/component' => $auth{writer} => json => $track)
  ->status_is(200)
  ->json_is('/product'     => $product->name)
  ->json_is('/component'   => $component->name)
  ->json_is('/current_run' => undef, 'tracked, no run yet');
my $id = $t->tx->res->json->{id};

$t->post_ok('/rest/signalboard/component' => $auth{writer} => json => $track)
  ->json_is('/error' => 1)
  ->json_like('/message' => qr/already tracked/, 'tracked only once');

$t->get_ok('/rest/signalboard/component' => $auth{reader})->status_is(200);
ok((grep { $_->{id} == $id } @{$t->tx->res->json}), 'anyone can list it');

###############################################################################
# Refused reports store nothing
###############################################################################

my $run_url = "/rest/signalboard/component/$id/run";
my %refused = (
  'private bug' => [
    qr/is not a public/,
    {themes => [{slug => 'a', title => 'A', bugs => [$private]}]}
  ],
  'bug in another component' => [
    qr/is not a public/,
    {themes => [{slug => 'a', title => 'A', bugs => [$elsewhere]}]}
  ],
  'bug twice' => [
    qr/more than once/,
    {
      themes       => [{slug => 'a', title => 'A', bugs => [$s1_open]}],
      unclassified => [$s1_open]
    }
  ],
  'slug twice' => [
    qr/more than once/,
    {
      themes => [
        {slug => 'a', title => 'A', bugs => [$s1_open]},
        {slug => 'a', title => 'B', bugs => [$s2_open]}
      ]
    }
  ],
  'bad slug' => [
    qr/slug/, {themes => [{slug => 'Not A Slug', title => 'A', bugs => [$s1_open]}]}
  ],
  'no title'    => [qr/title/, {themes => [{slug => 'a', bugs => [$s1_open]}]}],
  'empty theme' => [
    qr/one or more bug ids/,
    {themes => [{slug => 'a', title => 'A', bugs => []}]}
  ],
  'no bugs'             => [qr/no bugs/,         {themes => []}],
  'theme not an object' => [qr/list of objects/, {themes => [0]}],
);

foreach my $case (sort keys %refused) {
  my ($message, $report) = @{$refused{$case}};
  $t->post_ok($run_url => $auth{writer} => json => $report)
    ->json_is('/error' => 1)
    ->json_like('/message' => $message, "refused: $case");
}
$t->post_ok($run_url => $auth{reader} => json => {unclassified => [$s1_open]})
  ->json_is('/error' => 1, 'uploading needs signalboard_group');

$t->get_ok("/rest/signalboard/component/$id/themes" => $auth{writer})
  ->json_is('/run' => undef, 'no refused report was stored');

###############################################################################
# A run, as different viewers see it
###############################################################################

my $report = {
  source => 'signalboard-api.t',
  themes => [
    {
      slug             => 'crashes',
      title            => 'Crashes',
      summary          => 'It crashes.',
      measurement_plan => 'Count crash reports.',
      bugs             => [$s1_open, $s1_closed],
    },
    {slug => 'sync', title => 'Sync', bugs => [$s2_open, $s4_open]},
  ],
  unclassified => [$na_open],
};

$t->post_ok($run_url => $auth{writer} => json => $report)
  ->status_is(200)
  ->json_is('/source'  => 'signalboard-api.t')
  ->json_is('/creator' => $writer->login, 'run stored');
my $run_id = $t->tx->res->json->{id};

# Default weights: S1 4, S2 3, S4 1, N/A 0, closed bugs 0. Both themes weigh
# 4, and sync, with more open bugs, ranks first.
my $themes_url = "/rest/signalboard/component/$id/themes";
$t->get_ok($themes_url => $auth{reader})
  ->status_is(200)
  ->json_is('/run/id'                    => $run_id)
  ->json_is('/themes/0/slug'             => 'sync')
  ->json_is('/themes/0/weight'           => 4)
  ->json_is('/themes/0/open_count'       => 2)
  ->json_is('/themes/0/severity'         => {S2 => 1, S4 => 1})
  ->json_is('/themes/1/slug'             => 'crashes')
  ->json_is('/themes/1/weight'           => 4)
  ->json_is('/themes/1/bug_count'        => 2)
  ->json_is('/themes/1/open_count'       => 1)
  ->json_is('/themes/1/measurement_plan' => 'Count crash reports.')
  ->json_is('/themes/1/bugs'             => [$s1_open, $s1_closed])
  ->json_is('/unclassified/bugs'         => [$na_open])
  ->json_is('/unclassified/bug_count'    => 1)
  ->json_is('/unclassified/weight'       => 0, 'themes, heaviest first');

# A bug that becomes private drops out of every count for viewers who can't
# see it, and a theme with no visible bugs is not shown at all.
make_private($s2_open);
make_private($s4_open);
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/themes/0/slug' => 'crashes')
  ->json_hasnt('/themes/1', 'a theme of hidden bugs is hidden');
add_to_group($reader, $secret);
Bugzilla->memcached->clear_all();
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/themes/0/slug'     => 'sync')
  ->json_is('/themes/0/redacted' => Mojo::JSON->false)
  ->json_is('/themes/0/title'    => 'Sync', 'a group member sees it');
$dbh->do('DELETE FROM user_group_map WHERE group_id = ?', undef, $secret->id);
Bugzilla->memcached->clear_all();
make_public($s4_open);

# A theme with only some of its bugs hidden keeps its slug and visible counts,
# but not the text that may describe the hidden bugs.
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/themes/1/slug'     => 'sync')
  ->json_is('/themes/1/bugs'     => [$s4_open])
  ->json_is('/themes/1/redacted' => Mojo::JSON->true)
  ->json_is('/themes/1/title'    => undef)
  ->json_is('/themes/1/summary'  => undef)
  ->json_is(
  '/themes/1/measurement_plan' => undef,
  'partly hidden theme redacted'
  );
$t->get_ok('/rest/signalboard/rank?themes=1' => $auth{reader});
my ($ranked_sync)
  = grep { $_->{slug} eq 'sync' && $_->{component} eq $component->name }
  @{$t->tx->res->json};
is($ranked_sync->{title}, undef, 'redacted in the theme ranking too');
make_public($s2_open);

# Deleting a hidden bug doesn't reveal the text that may describe it.
# Requests leave the usage mode and user set; restore both to change bugs.
Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->set_user($admin);
my $doomed = new_bug('S2');
$t->post_ok(
  $run_url => $auth{writer} => json => {
    themes => [{slug => 'doomed', title => 'Doomed', bugs => [$s1_open, $doomed]}]
  }
)->status_is(200);
make_private($doomed);
Bugzilla::Bug->new($doomed)->remove_from_db();
@created_bugs = grep { $_->id != $doomed } @created_bugs;
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/themes/0/slug'     => 'doomed')
  ->json_is('/themes/0/redacted' => Mojo::JSON->true)
  ->json_is(
  '/themes/0/title' => undef,
  'redacted after a hidden bug is deleted'
  );

# Back to the first run's themes.
$t->post_ok($run_url => $auth{writer} => json => $report)->status_is(200);
$run_id = $t->tx->res->json->{id};

###############################################################################
# Bugs, filtered
###############################################################################

my $bugs_url = "/rest/signalboard/component/$id/bugs";

sub bug_ids {
  return [map { $_->{id} } @{$t->tx->res->json->{bugs}}];
}

$t->get_ok("$bugs_url?theme=crashes" => $auth{reader})->status_is(200);
is_deeply(bug_ids(), [$s1_open, $s1_closed], 'filtered by theme');
$t->get_ok("$bugs_url?severity=S2&severity=S4" => $auth{reader});
is_deeply(bug_ids(), [$s2_open, $s4_open], 'filtered by severities');
$t->get_ok("$bugs_url?unclassified=true" => $auth{reader})
  ->json_is('/bugs/0/theme'  => undef)
  ->json_is('/bugs/0/weight' => 0);
is_deeply(bug_ids(), [$na_open], 'only unclassified bugs');
$t->get_ok("$bugs_url?unclassified=maybe" => $auth{reader})
  ->json_is('/error' => 1, 'unclassified must be a boolean');
$t->get_ok("$bugs_url?theme=sync" => $auth{reader})
  ->json_is('/bugs/0/theme'    => 'sync')
  ->json_is('/bugs/0/severity' => 'S2')
  ->json_is('/bugs/0/weight'   => 3, 'a bug carries its theme and weight');

###############################################################################
# Ranking
###############################################################################

$t->get_ok('/rest/signalboard/rank' => $auth{reader})->status_is(200);
my ($ranked) = grep { $_->{id} == $id } @{$t->tx->res->json};
is($ranked->{weight},     8, 'component weight is every visible open bug');
is($ranked->{open_count}, 4, 'component open count');

$t->get_ok('/rest/signalboard/rank?themes=1' => $auth{reader})->status_is(200);
my @mine = grep {
  $_->{component} eq $component->name && $_->{product} eq $product->name
} @{$t->tx->res->json};
is_deeply(
  [map { $_->{slug} } @mine],
  ['sync', 'crashes'],
  'themes ranked across components'
);

###############################################################################
# A new run becomes current
###############################################################################

$t->post_ok(
  $run_url => $auth{writer} => json => {
    themes => [{slug => 'everything', title => 'Everything', bugs => [$s1_open]}]
  }
)->status_is(200);
my $next_run = $t->tx->res->json->{id};
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/run/id'        => $next_run)
  ->json_is('/themes/0/slug' => 'everything')
  ->json_hasnt('/themes/1', 'the newest run is current');

###############################################################################
# Untracking
###############################################################################

$t->delete_ok("/rest/signalboard/component/$id" => $auth{reader})
  ->json_is('/error' => 1, 'untracking needs signalboard_group');
$t->delete_ok("/rest/signalboard/component/$id" => $auth{writer})
  ->status_is(200)
  ->json_is('/id' => $id, 'untracked');
$t->get_ok($themes_url => $auth{reader})
  ->json_is('/error' => 1)
  ->json_like('/message' => qr/no Signalboard tracked component/, 'gone');
ok(
  !$dbh->selectrow_array(
    'SELECT COUNT(*) FROM signalboard_runs WHERE id IN (?, ?)', undef,
    $run_id,                                                    $next_run
  ),
  'its runs are deleted with it'
);

###############################################################################
# Cleanup
###############################################################################

Bugzilla->set_user($admin);
$dbh->do('DELETE FROM bug_group_map WHERE group_id = ?', undef, $secret->id);
$_->remove_from_db() foreach @created_bugs;
$secret->remove_from_db();
Bugzilla->memcached->clear_all();

done_testing();
