# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2093766: Comments are collapsed and expanded with the Timeline and Tags
# menus, a collapsed comment has an Expand button, and the comment actions are
# revealed with a long press on a touchscreen.

use strict;
use warnings;
use lib qw(lib ../../lib ../../local/lib/perl5);

use QA::Util;
use QA::Tests qw(create_bug_fields);
use Test::More;
use Test::Mojo;

my ($sel, $config) = get_selenium();

my $rest = "$config->{browser_url}/rest";
my $t    = Test::Mojo->new;

sub api_key_header {
  my ($user) = @_;
  return {'X-Bugzilla-API-Key' => $config->{"${user}_user_api_key"}};
}

my %bug = %{create_bug_fields($config)};
delete $bug{creator};
$t->post_ok("$rest/bug" => api_key_header('admin') => json =>
    {%bug, summary => 'Comment headers', description => 'Description'})
  ->status_is(200, 'The bug is filed');
my $bug_id = $t->tx->res->json('/id');

sub add_comment {
  my ($text, $tag) = @_;
  $t->post_ok("$rest/bug/$bug_id/comment" => api_key_header('unprivileged') =>
      json => {comment => $text})->status_is(201, 'A comment is added');
  my $id = $t->tx->res->json('/id');
  $t->put_ok("$rest/bug/comment/$id/tags" => api_key_header('admin') => json =>
      {comment_id => $id, add => [$tag]})->status_is(200, "... and tagged $tag");
}

# jQuery would turn 404 into a number, which used to break the Tags menu.
add_comment('A comment', '404');
add_comment('Buy this',  'spam');

# A change is shown as part of a comment if the same user made both in the same
# second, so make sure this one is later than the description.
sleep 2;
$t->put_ok("$rest/bug/$bug_id" => api_key_header('admin') => json =>
    {whiteboard => 'comment-headers'})
  ->status_is(200, 'A field is changed with no comment');

# The visible change sets, by type. Comment 2 is hidden by default.
sub expanded {
  return $sel->driver->execute_script(<<'JS');
return [...document.querySelectorAll('#main-inner .change-set')]
  .filter(set => set.querySelector('.comment-text, .activity').getClientRects().length)
  .map(set => (set.querySelector('.comment') ? set.id : 'change'))
  .join(' ');
JS
}

sub click_js {
  my ($selector) = @_;
  $sel->driver->execute_script(
    "document.querySelector(arguments[0]).click()", $selector);
}

log_in($sel, $config, 'admin');
go_to_bug($sel, $bug_id, 1);

is(expanded(), 'c0 c1 change', 'The spam comment is hidden by default');

click_js('#view-collapse-all');
is(expanded(), '', 'Collapse All hides everything');

click_js('#c1 .expand-btn');
is(expanded(), 'c1', 'The Expand button shows one comment');

click_js('#view-expand-all');
is(expanded(), 'c0 c1 c2 change', 'Expand All shows everything');

click_js('#view-reset');
is(expanded(), 'c0 c1 change', 'Reset restores the default');

click_js('#view-comments-only');
is(expanded(), 'c0 c1', 'Comments Only hides changes and spam');

click_js('#comment-tags-menu [data-comment-tag="404"]');
is(expanded(), 'c1', 'The Tags menu shows comments with the tag');

click_js('#comment-tags-menu [data-comment-tag=""]');
is(expanded(), 'c0 c1 change', 'Reset in the Tags menu restores the default');

# Send a touch to the header of comment 1.
sub touch_header {
  my ($type) = @_;
  $sel->driver->execute_script(<<'JS', $type);
document.querySelector('#c1 .change-info').dispatchEvent(
  new PointerEvent(arguments[0], {bubbles: true, pointerType: 'touch', isPrimary: true}));
JS
}

sub actions_revealed {
  return $sel->driver->execute_script(
    q{return document.querySelector('#c1').matches('.show-actions') ? 1 : 0});
}

touch_header('pointerdown');
touch_header('pointerup');
sleep 1;
is(actions_revealed(), 0, 'A tap does not reveal the comment actions');

touch_header('pointerdown');
sleep 1;
touch_header('pointerup');
is(actions_revealed(), 1, 'A long press reveals the comment actions');

logout($sel);

done_testing();
