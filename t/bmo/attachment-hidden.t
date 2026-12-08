#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Attachments hidden by default (attachments.ishidden): setting the flag on
# create and update, the activity it leaves, the REST API, how the bug page
# collapses hidden rows, and the scripts/hide-attachments.pl backfill.

use 5.10.1;
use strict;
use warnings;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Test::More;
use Test::Mojo;

use Bugzilla;
use Bugzilla::Attachment;
use Bugzilla::Bug;
use Bugzilla::Constants;
use Bugzilla::Field;
use Bugzilla::Test::Util qw(create_bug create_user issue_api_key);
use Bugzilla::Util       qw(mojo_user_agent);
use MIME::Base64         qw(encode_base64);
BEGIN { Bugzilla->extensions }

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh   = Bugzilla->dbh;
my $admin = Bugzilla::User->check({id => 1});
my $bot   = create_user("attach-hidden-bot-$$\@mozilla.example", '*');
Bugzilla->set_user($admin);

###############################################################################
# Helpers
###############################################################################

sub new_bug {
  return create_bug(
    short_desc  => 'Hidden attachment test',
    product     => 'Firefox',
    component   => 'General',
    bug_type    => 'defect',
    version     => 'Trunk',
    comment     => 'Hidden attachment test',
    assigned_to => 'nobody@mozilla.org',
  );
}

sub attach {
  my ($bug, $submitter, $filename, %params) = @_;
  Bugzilla->set_user($submitter);
  my $attachment = Bugzilla::Attachment->create({
    bug         => $bug,
    data        => "$filename\n",
    description => $filename,
    filename    => $filename,
    ispatch     => 0,
    isprivate   => 0,
    mimetype    => 'text/plain',
    %params,
  });
  Bugzilla->set_user($admin);
  return $attachment;
}

# The ishidden column straight from the DB, bypassing any object cache.
sub hidden_in_db {
  my ($id) = @_;
  return $dbh->selectrow_array(
    'SELECT ishidden FROM attachments WHERE attach_id = ?',
    undef, $id);
}

my $field_id = Bugzilla::Field->new({name => 'attachments.ishidden'})->id;

sub hidden_activity {
  my ($id) = @_;
  return $dbh->selectall_arrayref(
    'SELECT removed, added FROM bugs_activity WHERE attach_id = ? AND fieldid = ?',
    undef, $id, $field_id
  );
}

###############################################################################
# Create and update
###############################################################################

my $bug    = new_bug();
my $bug_id = $bug->id;
my $none   = new_bug();    # a bug with no hidden attachment
attach($none, $admin, 'visible.txt');

my $plain = attach($bug, $admin, 'plain.txt');
is($plain->ishidden, 0, 'an attachment is not hidden by default');

my $hidden = attach($bug, $admin, 'hidden.txt', ishidden => 1);
is($hidden->ishidden,         1, 'ishidden can be set on create');
is(hidden_in_db($hidden->id), 1, 'and is stored');
is_deeply(hidden_activity($hidden->id), [], 'creating leaves no activity');

my $attachment = Bugzilla::Attachment->new($plain->id);
$attachment->set_is_hidden(1);
my $changes = $attachment->update;
is_deeply($changes->{ishidden}, [0, 1],
  'set_is_hidden is reported as a change');
is(hidden_in_db($plain->id), 1, 'and is stored');
is_deeply(hidden_activity($plain->id), [[0, 1]], 'and is logged as activity');

$attachment->set_is_hidden(0);
$attachment->update;
is(hidden_in_db($plain->id), 0, 'an attachment can be unhidden');

###############################################################################
# Backfill script
###############################################################################

my $backfill_bug = new_bug();
my $bot_log      = attach($backfill_bug, $bot,   'mozilla-bisect.log');
my $bot_other    = attach($backfill_bug, $bot,   'testcase.html');
my $human_log    = attach($backfill_bug, $admin, 'mozilla-crash.log');

# _ in the prefix must match itself only, not any character.
my $bot_underscore = attach($backfill_bug, $bot, 'mozillaXlog.txt');

sub backfill {
  my @args = @_;
  my $out  = qx{$^X scripts/hide-attachments.pl @args 2>&1};
  return ($? >> 8, $out);
}

my ($status, $out)
  = backfill('--submitter', $bot->login, '--filename-prefix', 'mozilla-');
is($status, 0, 'backfill dry run succeeds');
like(
  $out,
  qr/^1 attachment\(s\) to hide$/m,
  'and counts the matching attachments'
);
is(hidden_in_db($bot_log->id), 0, 'and changes nothing');

($status, $out)
  = backfill('--submitter', $bot->login, '--filename-prefix', 'mozilla_',
  '--doit');
is(hidden_in_db($bot_underscore->id),
  0, 'a LIKE wildcard in the prefix is literal');

($status, $out)
  = backfill('--submitter', $bot->login, '--filename-prefix', 'mozilla-',
  '--doit');
is($status,                    0, 'backfill succeeds');
is(hidden_in_db($bot_log->id), 1, 'the matching bot attachment is hidden');
is(hidden_in_db($bot_other->id),
  0, 'a bot attachment without the prefix is not');
is(hidden_in_db($human_log->id), 0, 'another submitter\'s attachment is not');
is_deeply(hidden_activity($bot_log->id), [], 'the backfill logs no activity');

($status, $out) = backfill('--submitter', $bot->login);
like(
  $out,
  qr/^2 attachment\(s\) to hide$/m,
  'without a prefix every unhidden attachment of the submitter counts'
);

###############################################################################
# The bug page, over HTTP against the server test_bmo starts
###############################################################################

SKIP: {
  skip 'BZ_BASE_URL is not set: no web server to test against', 1
    unless $ENV{BZ_BASE_URL};

  my $dom
    = mojo_user_agent()
    ->get("$ENV{BZ_BASE_URL}show_bug.cgi?id=$bug_id")
    ->result->dom;

  my $row = $dom->at(qq{#attachments tr[data-attachment-id="@{[$hidden->id]}"]});
  ok($row, 'the hidden attachment has a row');
  like($row ? $row->attr('class') : '', qr/\battach-hidden\b/,
    'marked as hidden');
  like($row ? $row->attr('style') // '' : '',
    qr/display:\s*none/, 'and collapsed by default');

  $row = $dom->at(qq{#attachments tr[data-attachment-id="@{[$plain->id]}"]});
  unlike($row ? $row->attr('class') : '',
    qr/\battach-hidden\b/, 'an unhidden attachment is not marked');
  ok($dom->at('#attachments-hidden-btn'), 'the Show Hidden button is shown');

  my $other
    = mojo_user_agent()
    ->get("$ENV{BZ_BASE_URL}show_bug.cgi?id=@{[$none->id]}")
    ->result->dom;
  ok(!$other->at('#attachments-hidden-btn'),
    'no Show Hidden button without hidden attachments');
}

###############################################################################
# REST API, in-process. Last: after a Test::Mojo request, creating bugs or
# attachments in this process trips over the finished request's controller.
###############################################################################

my %auth = ('X-Bugzilla-API-Key' => issue_api_key($admin->login)->api_key);
my $t    = Test::Mojo->new('Bugzilla::App');

$t->post_ok(
  "/rest/bug/$bug_id/attachment" => \%auth => json => {
    ids          => [$bug_id],
    data         => encode_base64("rest\n"),
    file_name    => 'rest.txt',
    summary      => 'REST hidden attachment',
    content_type => 'text/plain',
    is_hidden    => 1,
  }
)->status_is(201);
my ($rest_id) = keys %{$t->tx->res->json->{attachments} // {}};
ok($rest_id, 'REST create returns the new attachment');
is(hidden_in_db($rest_id), 1, 'REST create stores is_hidden');

$t->get_ok("/rest/bug/attachment/$rest_id" => \%auth)->status_is(200)->json_is(
  "/attachments/$rest_id/is_hidden" => 1,
  'REST get returns is_hidden'
);

$t->put_ok(
  "/rest/bug/attachment/$rest_id" => \%auth => json => {is_hidden => 0})
  ->status_is(200)
  ->json_is(
  '/attachments/0/changes/is_hidden/added' => '0',
  'REST update reports the is_hidden change'
  );
is(hidden_in_db($rest_id), 0, 'REST update stores is_hidden');

# The query string sends booleans as the strings "true" and "false".
$t->put_ok("/rest/bug/attachment/$rest_id?is_hidden=true" => \%auth)
  ->status_is(200);
is(hidden_in_db($rest_id), 1, 'REST update stores is_hidden=true as 1');

$t->put_ok("/rest/bug/attachment/$rest_id?is_hidden=false" => \%auth)
  ->status_is(200);
is(hidden_in_db($rest_id), 0, 'REST update stores is_hidden=false as 0');

$t->put_ok(
  "/rest/bug/attachment/$rest_id" => \%auth => json => {is_hidden => 'maybe'})
  ->status_is(400)
  ->json_like('/message' => qr/is_hidden must be true or false/);
is(hidden_in_db($rest_id), 0, 'REST update rejects a non-boolean is_hidden');

done_testing;
