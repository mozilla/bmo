# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# One upload of themes for a tracked component: the themes, and every bug the
# run considered, each in at most one theme. Runs are never edited; a new
# upload makes a new run.

package Bugzilla::Extension::Signalboard::Run;

use 5.10.1;
use strict;
use warnings;

use base qw(Bugzilla::Object);

use Bugzilla::Error;
use Bugzilla::Extension::Signalboard::Theme;
use Bugzilla::User;
use Bugzilla::Util qw(detaint_natural trim);

use List::Util qw(first);

use constant DB_TABLE   => 'signalboard_runs';
use constant NAME_FIELD => 'id';
use constant LIST_ORDER => 'id';

use constant DB_COLUMNS => qw(
  id
  tracked_component_id
  creator_id
  creation_ts
  source
);

use constant UPDATE_COLUMNS => ();

use constant MAX_SOURCE_LENGTH => 255;

use constant VALIDATORS => {
  creator_id  => \&_check_creator_id,
  creation_ts => \&_check_creation_ts,
  source      => \&_check_source,
};

sub tracked_component_id { return $_[0]->{tracked_component_id}; }
sub creator_id           { return $_[0]->{creator_id}; }
sub creation_ts          { return $_[0]->{creation_ts}; }
sub source               { return $_[0]->{source}; }

sub creator {
  my ($self) = @_;
  return $self->{creator}
    //= Bugzilla::User->new({id => $self->creator_id, cache => 1});
}

sub themes {
  my ($self) = @_;
  return $self->{themes}
    //= Bugzilla::Extension::Signalboard::Theme->match({run_id => $self->id});
}

# Every bug the run considered, as {bug_id, theme_id}; theme_id is undef for
# an unclassified bug. Not filtered by visibility: see
# Bugzilla::Extension::Signalboard::Stats for that.
sub bug_rows {
  my ($self) = @_;
  return $self->{bug_rows} //= Bugzilla->dbh->selectall_arrayref(
    'SELECT bug_id, theme_id FROM signalboard_run_bugs WHERE run_id = ?
      ORDER BY bug_id', {Slice => {}}, $self->id
  );
}

# Creates a run from an uploaded report:
#   tracked_component  the Bugzilla::Extension::Signalboard::TrackedComponent
#   creator            the Bugzilla::User uploading it
#   source             optional: what produced it, such as the model name
#   themes             [{slug, title, summary, measurement_plan, bugs => [ids]}]
#   unclassified       optional: [ids] considered but put in no theme
# Every bug must be a public bug in the tracked component, and in the report
# once. Either the whole run is stored or, on an error, none of it.
sub create_from_report {
  my ($class, $params) = @_;
  my $tracked = $params->{tracked_component};

  my ($themes, $theme_of) = _check_report($params);
  _check_bugs_eligible([sort { $a <=> $b } keys %$theme_of], $tracked->component);

  my $dbh = Bugzilla->dbh;
  $dbh->bz_start_transaction();

  my $run = $class->create({
    tracked_component_id => $tracked->id,
    creator_id           => $params->{creator}->id,
    source               => $params->{source},
  });

  my %theme_id;
  foreach my $theme (@$themes) {
    my $created = Bugzilla::Extension::Signalboard::Theme->create({
      run_id           => $run->id,
      slug             => $theme->{slug},
      title            => $theme->{title},
      summary          => $theme->{summary},
      measurement_plan => $theme->{measurement_plan},
      bug_count        => scalar @{$theme->{bugs}},
    });
    $theme_id{$theme->{slug}} = $created->id;
  }

  my $sth = $dbh->prepare(
    'INSERT INTO signalboard_run_bugs (run_id, bug_id, theme_id) VALUES (?, ?, ?)');
  foreach my $bug_id (sort { $a <=> $b } keys %$theme_of) {
    my $slug = $theme_of->{$bug_id};
    $sth->execute($run->id, $bug_id, defined $slug ? $theme_id{$slug} : undef);
  }

  $dbh->bz_commit_transaction();
  return $run;
}

# Checks the shape of a report. Returns its themes and a map of every bug id
# to the slug of its theme, or to undef for an unclassified bug.
sub _check_report {
  my ($params)     = @_;
  my $themes       = $params->{themes}       // [];
  my $unclassified = $params->{unclassified} // [];

  _report_error('themes must be a list of objects')
    if ref $themes ne 'ARRAY' || grep { ref $_ ne 'HASH' } @$themes;
  _report_error('unclassified must be a list of bug ids')
    if ref $unclassified ne 'ARRAY';

  my (%theme_of, %seen_slug);
  my $add_bug = sub {
    my ($bug_id, $slug) = @_;
    my $id = $bug_id;
    _report_error('bug ids must be positive integers')
      if ref $id || !detaint_natural($id) || !$id;
    _report_error("bug $id is in the report more than once")
      if exists $theme_of{$id};
    $theme_of{$id} = $slug;
  };

  foreach my $theme (@$themes) {
    my $slug = Bugzilla::Extension::Signalboard::Theme->_check_slug($theme->{slug});
    _report_error("theme '$slug' is in the report more than once")
      if $seen_slug{$slug}++;
    $theme->{slug} = $slug;

    my $bugs = $theme->{bugs};
    _report_error("theme '$slug' must have a list of one or more bug ids")
      if ref $bugs ne 'ARRAY' || !@$bugs;
    $add_bug->($_, $slug) foreach @$bugs;
  }
  $add_bug->($_, undef) foreach @$unclassified;

  _report_error('the report has no bugs') if !%theme_of;
  return ($themes, \%theme_of);
}

# Signalboard only stores public bugs, so theme titles and summaries, which
# are written from the bugs, never describe a bug that some viewers can't see.
# The error doesn't say why a bug is refused, so it can't reveal whether a
# private bug exists.
sub _check_bugs_eligible {
  my ($bug_ids, $component) = @_;
  my $dbh = Bugzilla->dbh;

  my %eligible = map { $_ => 1 } @{
    $dbh->selectcol_arrayref(
      'SELECT bugs.bug_id FROM bugs
        WHERE ' . $dbh->sql_in('bugs.bug_id', $bug_ids) . '
          AND bugs.component_id = ?
          AND NOT EXISTS (SELECT 1 FROM bug_group_map
                           WHERE bug_group_map.bug_id = bugs.bug_id)', undef,
      $component->id
    )
  };

  my $refused = first { !$eligible{$_} } @$bug_ids;
  ThrowUserError('signalboard_bug_not_eligible',
    {bug_id => $refused, component => $component})
    if defined $refused;
}

sub _report_error {
  my ($reason) = @_;
  ThrowUserError('signalboard_report_invalid', {reason => $reason});
}

sub _check_creator_id {
  my ($invocant, $creator_id) = @_;
  return Bugzilla::User->check({id => $creator_id})->id;
}

sub _check_creation_ts {
  return Bugzilla->dbh->selectrow_array('SELECT LOCALTIMESTAMP(0)');
}

sub _check_source {
  my ($invocant, $source) = @_;
  $source = trim($source // '');
  ThrowUserError('signalboard_report_invalid',
    {reason => 'source must be at most ' . MAX_SOURCE_LENGTH . ' characters'})
    if length $source > MAX_SOURCE_LENGTH;
  return $source;
}

1;
