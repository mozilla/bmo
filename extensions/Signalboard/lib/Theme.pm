# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# A group of related bugs within one run. Slugs are unique within a run but
# can change between runs, so never match themes across runs by slug.

package Bugzilla::Extension::Signalboard::Theme;

use 5.10.1;
use strict;
use warnings;

use base qw(Bugzilla::Object);

use Bugzilla::Error;
use Bugzilla::Util qw(trim);

use constant DB_TABLE   => 'signalboard_themes';
use constant NAME_FIELD => 'slug';
use constant LIST_ORDER => 'id';

use constant DB_COLUMNS => qw(
  id
  run_id
  slug
  title
  summary
  measurement_plan
  bug_count
);

use constant UPDATE_COLUMNS => ();

use constant MAX_SLUG_LENGTH  => 64;
use constant MAX_TITLE_LENGTH => 255;

use constant VALIDATORS => {
  slug             => \&_check_slug,
  title            => \&_check_title,
  summary          => \&_check_text,
  measurement_plan => \&_check_text,
};

sub run_id           { return $_[0]->{run_id}; }
sub slug             { return $_[0]->{slug}; }
sub title            { return $_[0]->{title}; }
sub summary          { return $_[0]->{summary}; }
sub measurement_plan { return $_[0]->{measurement_plan}; }
sub bug_count        { return $_[0]->{bug_count}; }

sub _check_slug {
  my ($invocant, $slug) = @_;
  $slug = trim($slug // '');
  ThrowUserError('signalboard_theme_slug_invalid', {slug => $slug})
    if length $slug > MAX_SLUG_LENGTH || $slug !~ /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
  return $slug;
}

sub _check_title {
  my ($invocant, $title) = @_;
  $title = trim($title // '');
  ThrowUserError('signalboard_theme_title_invalid', {max => MAX_TITLE_LENGTH})
    if $title eq '' || length $title > MAX_TITLE_LENGTH;
  return $title;
}

sub _check_text {
  my ($invocant, $text) = @_;
  return trim($text // '');
}

1;
