# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2093766: Comments are collapsed and expanded with the Timeline and Tags
# menus, a collapsed comment has an Expand button, and the comment actions are
# in a menu.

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

# The state of the actions menu on comment 1: the visible items, or an empty
# string if the menu is closed.
sub menu_items {
  return $sel->driver->execute_script(<<'JS');
return [...document.querySelectorAll('#c1 .comment-actions [role="menuitem"]')]
  .filter(item => item.getClientRects().length)
  .map(item => item.textContent.trim())
  .join(' ');
JS
}

sub press_key {
  my ($key) = @_;
  $sel->driver->execute_script(<<'JS', $key);
document.activeElement.dispatchEvent(
  new KeyboardEvent('keydown', {key: arguments[0], bubbles: true, cancelable: true}));
JS
}

is(menu_items(), '', 'The actions menu is closed by default');

click_js('#c1 .comment-menu-btn');
like(
  menu_items(),
  qr/^Copy Link Copy (?:Markdown|Text) Quote Reply .*\bTag$/,
  'The button opens the actions menu'
);

press_key('End');
is(
  $sel->driver->execute_script(
    'return document.activeElement.textContent.trim()'),
  'Tag',
  'The End key moves to the last item'
);

press_key('Escape');
is(menu_items(), '', 'The Escape key closes the menu');

click_js('#c1 .comment-menu-btn');
click_js('#c1 .tag-btn');
is(menu_items(), '', 'Choosing an item closes the menu');
ok(
  $sel->driver->execute_script(
    q{return !!document.querySelector('#c1 #ctag').getClientRects().length}),
  '... and runs the action'
);

# The copy items. The copied text is what the author wrote, without the lines
# that are generated for an attachment.
$t->post_ok("$rest/bug/$bug_id/attachment" => api_key_header('admin') =>
    json => {
    data         => 'bG9n',
    file_name    => 'log.txt',
    summary      => 'Log file',
    content_type => 'text/plain',
    comment      => 'See the **log**',
    })->status_is(201, 'An attachment is added with a comment');
go_to_bug($sel, $bug_id, 1);

# The clipboard is not available over HTTP, so see what would be copied.
sub copied {
  my ($selector) = @_;
  $sel->driver->execute_script(<<'JS', $selector);
const button = [...document.querySelectorAll('#main-inner .comment')].pop()
  .querySelector(arguments[0]);
window.copied = '';
Bugzilla.Clipboard.copy = async data => {
  window.copied = typeof data === 'string' ? data : await (await data['text/plain']).text();
};
button.disabled = false;
button.click();
JS
  for (1 .. 20) {
    my $copied = $sel->driver->execute_script('return window.copied');
    return $copied if $copied;
    sleep 1;
  }
  return '';
}

like(copied('.copy-link-btn'),
  qr/show_bug\.cgi\?id=$bug_id#c3$/, 'Copy Link copies the URL of the comment');
is(copied('.copy-text-btn'),
  'See the **log**', 'Copy Markdown copies the original text');

logout($sel);

done_testing();
