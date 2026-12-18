#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2093766: Accounts on the domains reserved for bots have a Bot label and a
# dedicated icon in the comment and change headers on the bug page. Hackbot's
# comments with run details have an AI label instead of the Bot label.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla;
BEGIN { Bugzilla->extensions }
use Bugzilla::Bug;
use Bugzilla::Config qw(SetParam write_params);
use Bugzilla::Constants;
use Bugzilla::Test::Util qw(create_user);
use Bugzilla::User;
use Bugzilla::Util qw(mojo_user_agent);
use Test::More;

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my %is_bot = (
  'label-test@bmo.tld'         => 1,
  'label-test@bots.tld'        => 1,
  'label-test@bugs.tld'        => 1,
  'label-test@mozilla.tld'     => 1,
  'Label-Test@BMO.tld'         => 1,
  'label-test@example.tld'     => 0,
  'label-test@notbmo.tld'      => 0,
  'label-test@sub.bmo.tld'     => 0,
  'label-test@bmo.tld.example' => 0,
  'label-test@bmoxtld'         => 0,
  'bmo.tld@mozilla.example'    => 0,
);

foreach my $login (sort keys %is_bot) {
  my $user = bless {login_name => $login}, 'Bugzilla::User';
  is($user->is_bot, $is_bot{$login},
    "$login is " . ($is_bot{$login} ? 'a bot' : 'not a bot'));
  like($user->gravatar, qr{^https?://.+/bot\.svg$}, '... and has the bot icon')
    if $is_bot{$login};
}

# The web server reads params from the database, so put this one back afterwards.
my $original_hackbot_user;

END {
  if (defined $original_hackbot_user) {
    SetParam('hackbot_user', $original_hackbot_user);
    write_params();
  }
}

SKIP: {
  skip 'BZ_BASE_URL is not set: no web server to test against', 1
    unless $ENV{BZ_BASE_URL};

  my $admin = Bugzilla::User->check({id => 1});
  my $bot   = create_user("bot-label-$$\@bmo.tld", '*');

  Bugzilla->set_user($admin);
  my $bug = Bugzilla::Bug->create({
    short_desc   => 'Bot label test bug',
    product      => 'Firefox',
    component    => 'General',
    bug_type     => 'defect',
    bug_severity => 'normal',
    groups       => [],
    op_sys       => 'Unspecified',
    rep_platform => 'Unspecified',
    version      => 'Trunk',
    keywords     => [],
    cc           => [],
    comment      => 'Filed by a human',
    assigned_to  => 'nobody@mozilla.org',
  });

  Bugzilla->set_user($bot);
  $bug = Bugzilla::Bug->check($bug->id);
  $bug->add_comment('Posted by a bot');
  $bug->update();

  $original_hackbot_user = Bugzilla->params->{hackbot_user} // '';
  SetParam('hackbot_user', $bot->login);
  write_params();

  $bug = Bugzilla::Bug->check($bug->id);
  $bug->add_comment(join "\n",
    '---', 'hackbot:', '  run: r1', '  action: a1', '  agent: bug-fix', '---', '',
    'Posted by Hackbot');
  $bug->update();

  # A field change with no comment has a separate header.
  Bugzilla->dbh->do(
    'INSERT INTO bugs_activity (bug_id, who, bug_when, fieldid, added, removed)
     VALUES (?, ?, LOCALTIMESTAMP(0) + INTERVAL 1 HOUR, ?, ?, ?)', undef,
    $bug->id, $bot->id,
    Bugzilla::Field->check('status_whiteboard')->id, 'new', 'old'
  );

  my $dom
    = mojo_user_agent()
    ->get("$ENV{BZ_BASE_URL}show_bug.cgi?id=@{[$bug->id]}")
    ->result->dom;

  my %header = (
    human   => $dom->at('#c0 .change-head'),
    bot     => $dom->at('#c1 .change-head'),
    hackbot => $dom->at('#c2 .change-head'),
    change  => $dom->at('.change-set:not([id^="c"]) .change-head'),
  );
  my %expected_label = (human => '', bot => 'Bot', hackbot => 'AI', change => 'Bot');

  foreach my $type (sort keys %header) {
    my $head = $header{$type};
    ok($head, "The $type header is rendered") or next;

    my $labels = $head->find('.user-role')->map('all_text')
      ->grep(sub {/^\s*(?:Bot|AI)\s*$/})->map(sub { s/\s//gr })->join(',');
    is($labels, $expected_label{$type}, '... with the expected label');

    my $icon = $head->at('.change-gravatar .gravatar');
    my $src  = $icon ? $icon->attr('src') : '';
    is($src =~ m{/bot\.svg$} ? 1 : 0,
      $type eq 'human' ? 0 : 1, '... and the expected icon');
  }

  # The icon is not specific to the bug page.
  foreach my $user ($admin, $bot) {
    my $image
      = mojo_user_agent()
      ->get("$ENV{BZ_BASE_URL}user_profile?user_id=@{[$user->id]}")
      ->result->dom->at('#gravatar');
    is(($image ? $image->attr('src') : '') =~ m{/bot\.svg$} ? 1 : 0,
      $user->is_bot, $user->login . ' has the expected icon on the profile page');
  }
}

done_testing;
