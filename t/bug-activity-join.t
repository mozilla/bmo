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
use Bugzilla::Test::MockParams;

use Test2::V0;

use Bugzilla::Bug;
use Bugzilla::Util qw(find_wrap_point);

# Bug 2098536: joining User Story activity chunks should recover the original
# text exactly, including any spaces and punctuation at the split.
sub round_trip {
  my ($value) = @_;
  my @chunks;
  while (length($value) > Bugzilla::Bug::MAX_LINE_LENGTH) {
    my $pos = find_wrap_point($value, Bugzilla::Bug::MAX_LINE_LENGTH);
    push @chunks, substr($value, 0, $pos);
    $value = substr($value, $pos);
  }
  push @chunks, $value;
  my $joined = '';
  $joined = Bugzilla::Bug::_join_activity_entries('cf_user_story', $joined, $_)
    for @chunks;
  return $joined;
}

my %values = (
  hyphen_split => ('a' x 200) . '-' . ('b' x 200),
  hard_split   => 'x' x 600,
  space_hyphen => ('word' x 60) . ' -' . ('c' x 200),
  comma_split  => join(',', ('item') x 120),
  space_split  => join(' ', ('word') x 120),

  bug_2085742_diff => "-autowebcompat-repro-status:success\n"
    . "-platform:android\n"
    . "-impact:content-missing\n"
    . "-configuration:general\n"
    . "-affects:all\n"
    . "-branch:release\n"
    . "-diagnosis-team:layout\n"
    . "-user-impact-score:30\n"
    . "-autowebcompat-repro-chrome-mask-fixed:false\n"
    . "-autowebcompat-repro-channels:nightly-android,stable-android\n",
);
for my $name (sort keys %values) {
  is(round_trip($values{$name}), $values{$name}, "$name joins back exactly");
}

done_testing;
