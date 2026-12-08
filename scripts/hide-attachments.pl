#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Marks the existing attachments of one submitter as hidden by default
# (attachments.ishidden), optionally only those whose filename starts with a
# given prefix. Used to backfill attachments that bots such as Bugmon uploaded
# before they could set is_hidden themselves.
#
# The flag only changes how the attachment list is displayed, so this updates
# the column directly: it writes no bugs_activity rows and leaves the
# attachment's modification_time and the bug's delta_ts alone. That keeps a
# backfill over many thousands of bugs out of bug histories, "changed since"
# searches and change notifications.

use 5.10.1;
use strict;
use warnings;

use File::Basename        qw(dirname);
use File::Spec::Functions qw(catdir rel2abs);

BEGIN {
  require lib;
  my $dir = rel2abs(catdir(dirname(__FILE__), '..'));
  lib->import($dir, catdir($dir, 'lib'), catdir($dir, qw(local lib perl5)));
}

use Bugzilla;
use Bugzilla::Constants;
use Bugzilla::User;
use Getopt::Long qw(:config gnu_getopt);

use constant BATCH_SIZE => 1000;

Bugzilla->usage_mode(USAGE_MODE_CMDLINE);

my ($submitter_login, $filename_prefix, $doit);
GetOptions(
  'submitter=s'       => \$submitter_login,
  'filename-prefix=s' => \$filename_prefix,
  'doit'              => \$doit,
  )
  && $submitter_login
  or die <<'EOF';
usage: hide-attachments.pl --submitter <login> [--filename-prefix <prefix>] [--doit]
  --submitter       : login of the account whose attachments are hidden
  --filename-prefix : only hide attachments whose filename starts with this
  --doit            : make the change; without it, only report the count
EOF

my $dbh       = Bugzilla->dbh;
my $submitter = Bugzilla::User->check({name => $submitter_login});

my $where = 'submitter_id = ? AND ishidden = 0';
my @bind  = ($submitter->id);
if (defined $filename_prefix && length $filename_prefix) {
  (my $escaped = $filename_prefix) =~ s/([!%_])/!$1/g;
  $where .= " AND filename LIKE ? ESCAPE '!'";
  push @bind, "$escaped%";
}

my $ids
  = $dbh->selectcol_arrayref(
  "SELECT attach_id FROM attachments WHERE $where ORDER BY attach_id",
  undef, @bind);

say scalar(@$ids), ' attachment(s) to hide';
exit unless $doit && @$ids;

my $done = 0;
while (my @batch = splice(@$ids, 0, BATCH_SIZE)) {
  $dbh->bz_start_transaction();
  $dbh->do('UPDATE attachments SET ishidden = 1 WHERE '
      . $dbh->sql_in('attach_id', \@batch));
  $dbh->bz_commit_transaction();

  Bugzilla->memcached->clear({table => 'attachments', id => $_}) for @batch;
  $done += @batch;
  say "hid $done";
}
