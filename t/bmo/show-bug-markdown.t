#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# show_bug.cgi?ctype=md exports a bug as Markdown. Fetched logged out, the
# export must carry the bug's fields and public comments while leaving out
# private comments and full email addresses, as the XML export does.

use 5.10.1;
use strict;
use warnings;
use lib qw( . lib qa/t/lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla;
use Bugzilla::Bug;
use Bugzilla::Constants;
use Bugzilla::User;
use Bugzilla::Util qw(mojo_user_agent);
use QA::Util;
use Test::More;
BEGIN { Bugzilla->extensions }

bail_out('Missing env: BZ_BASE_URL') unless $ENV{BZ_BASE_URL};

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $admin = Bugzilla::User->check({id => 1});
Bugzilla->set_user($admin);

my $bug = Bugzilla::Bug->create({
  short_desc   => 'Markdown export test bug',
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
  comment      => 'The first comment of the markdown export test bug',
  assigned_to  => 'nobody@mozilla.org',
});
{
  # Only insiders may mark a comment private; admin is in the admin group.
  # This changes the params of this test process only, not the web server's.
  local Bugzilla->params->{insidergroup} = 'admin';
  $bug->add_comment('A private note about the export', {isprivate => 1});
  $bug->update();
}
my $bug_id = $bug->id;

my $res
  = mojo_user_agent()->get("$ENV{BZ_BASE_URL}show_bug.cgi?id=$bug_id&ctype=md")
  ->result;

ok($res->is_success, 'markdown export returns a successful response');
like($res->headers->content_type,
  qr{^text/markdown\b}, 'markdown export is served as text/markdown');

my $md = $res->text;
like(
  $md,
  qr/^# Bug $bug_id - Markdown export test bug$/m,
  'export starts with the bug heading'
);
like($md, qr/^- \*\*Product:\*\* Firefox$/m,  'export lists bug fields');
like($md, qr/^## Comments$/m,                 'export has a comments section');
like($md, qr/^### Comment 0 - /m,             'export has the first comment');
like($md, qr/first comment of the markdown export/,
  'export includes public comment text');

# use_markdown is off on the test server, so comments stay literal text.
like(
  $md,
  qr/^    The first comment of the markdown export test bug$/m,
  'non-markdown comments are exported as indented code blocks'
);
unlike($md, qr/private note about the export/,
  'export leaves out private comments for logged out users');
unlike($md, qr/\@/, 'export hides email domains from logged out users');

my $filtered
  = mojo_user_agent()
  ->get(
  "$ENV{BZ_BASE_URL}show_bug.cgi?id=$bug_id&ctype=md&excludefield=short_desc")
  ->result->text;
like($filtered, qr/^# Bug $bug_id$/m,
  'excluding short_desc leaves the summary out of the heading');
unlike($filtered, qr/Markdown export test bug/,
  'excluding short_desc leaves the summary out of the export');

done_testing;
