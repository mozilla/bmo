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
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla::Test::MockLocalconfig (urlbase => 'http://bmo.test');
use Bugzilla::Test::MockDB;
use Bugzilla::Test::Util qw(create_bug create_user);
use Bugzilla::Bug;
use Bugzilla::Field;
use Bugzilla::User;
use Test2::V0;

# Bug 2098536: LogActivityEntry splits long values into rows of up to 254
# characters, and GetBugActivity must join them back into the original value.

create_user('automation@bmo.tld', '*');
Bugzilla->set_user(Bugzilla::User->super_user);
my $dbh = Bugzilla->dbh;
my $who = Bugzilla->user->id;
my $bug = create_bug(
  short_desc  => 'Bug for the activity join tests',
  comment     => 'Bug for the activity join tests',
  bug_type    => 'defect',
  assigned_to => 'nobody@mozilla.org',
);
my $field = 'status_whiteboard';
my $tick  = 0;

# The added value of $field as GetBugActivity shows it for the change at $when.
sub history_value {
  my ($when)       = @_;
  my ($operations) = Bugzilla::Bug::GetBugActivity($bug->id);
  my ($operation)  = grep { $_->{when} eq $when } @$operations;
  my ($change)     = grep { $_->{fieldname} eq $field } @{$operation->{changes}};
  return $change->{added};
}

sub round_trip {
  my ($value) = @_;
  my $when = sprintf('2026-12-16 00:00:%02d', $tick++);
  Bugzilla::Bug::LogActivityEntry($bug->id, $field, '', $value, $who, $when);
  return history_value($when);
}

my %values = (
  'hyphen split'                   => ('a' x 200) . '-' . ('b' x 100),
  'hard split'                     => 'x' x 300,
  'space split'                    => 'word ' x 60,
  'comma split'                    => 'w,' x 150,
  'three chunk hard split'         => 'x' x 600,
  'hard split after a space split' => ('word ' x 10) . ('y' x 600),
);
foreach my $split (sort keys %values) {
  is(round_trip($values{$split}), $values{$split}, "$split joins back as is");
}

# Activity logged before bug 169752 dropped the space at a space split.
my $when = '2026-12-16 00:01:00';
foreach my $chunk ('old words', 'more words') {
  $dbh->do(
    'INSERT INTO bugs_activity (bug_id, who, bug_when, fieldid, removed, added)
     VALUES (?, ?, ?, ?, ?, ?)', undef, $bug->id, $who, $when,
    get_field_id($field), '', $chunk
  );
}
is(
  history_value($when),
  'old words more words',
  'a separator dropped by old activity code is restored'
);

done_testing;
