# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Signalboard::Config;

use 5.10.1;
use strict;
use warnings;

use Bugzilla::Config::Common;

use JSON::MaybeXS qw(decode_json);
use Scalar::Util  qw(looks_like_number);
use Try::Tiny;

our $sortkey = 1320;

sub get_param_list {
  my ($class) = @_;

  return (
    {
      name    => 'signalboard_group',
      type    => 's',
      choices => \&get_all_group_names,
      default => 'editbugs',
      checker => \&check_group,
    },
    {
      name    => 'signalboard_severity_weights',
      type    => 't',
      default => '{"S1":4,"S2":3,"S3":2,"S4":1,"--":1}',
      checker => \&check_severity_weights,
    },
  );
}

# A JSON object of severity => weight, each weight a number of at least 0.
sub check_severity_weights {
  my ($value) = @_;
  my $weights = try { decode_json($value) };
  return 'Must be a JSON object such as {"S1":4,"S2":3}.'
    if ref $weights ne 'HASH';
  foreach my $severity (sort keys %$weights) {
    my $weight = $weights->{$severity};
    return "The weight of '$severity' must be a number of at least 0."
      if ref $weight || !looks_like_number($weight) || $weight < 0;
  }
  return '';
}

1;
