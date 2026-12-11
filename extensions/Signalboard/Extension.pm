# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Signalboard groups the bugs of a tracked component into themes, so they can
# be reviewed, ranked by severity weight and handed off to Jira.
#
# Grouping is done outside Bugzilla: an agent reads the component's bugs over
# REST and uploads its themes as a run (POST /rest/signalboard/component/<id>/run).
# Bugzilla stores the runs and serves per-viewer views of them: see
# Bugzilla::Extension::Signalboard::Stats.

package Bugzilla::Extension::Signalboard;

use 5.10.1;
use strict;
use warnings;

use base qw(Bugzilla::Extension);

our $VERSION = '1';

sub db_schema_abstract_schema {
  my ($self, $args) = @_;
  my $schema = $args->{schema};

  # A component whose bugs are grouped into themes.
  $schema->{signalboard_components} = {
    FIELDS => [
      id           => {TYPE => 'MEDIUMSERIAL', NOTNULL => 1, PRIMARYKEY => 1},
      component_id => {
        TYPE       => 'INT2',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'components', COLUMN => 'id', DELETE => 'CASCADE'}
      },
      creator_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'profiles', COLUMN => 'userid'}
      },
      creation_ts => {TYPE => 'DATETIME', NOTNULL => 1},
    ],
    INDEXES => [
      signalboard_components_component_idx =>
        {FIELDS => ['component_id'], TYPE => 'UNIQUE'},
    ],
  };

  # One upload of themes for a tracked component. The newest run is the
  # current one.
  $schema->{signalboard_runs} = {
    FIELDS => [
      id                   => {TYPE => 'MEDIUMSERIAL', NOTNULL => 1, PRIMARYKEY => 1},
      tracked_component_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES =>
          {TABLE => 'signalboard_components', COLUMN => 'id', DELETE => 'CASCADE'}
      },
      creator_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'profiles', COLUMN => 'userid'}
      },
      creation_ts => {TYPE => 'DATETIME',     NOTNULL => 1},
      source      => {TYPE => 'VARCHAR(255)', NOTNULL => 1, DEFAULT => "''"},
    ],
    INDEXES => [signalboard_runs_component_idx => ['tracked_component_id'],],
  };

  $schema->{signalboard_themes} = {
    FIELDS => [
      id     => {TYPE => 'MEDIUMSERIAL', NOTNULL => 1, PRIMARYKEY => 1},
      run_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'signalboard_runs', COLUMN => 'id', DELETE => 'CASCADE'}
      },
      slug             => {TYPE => 'VARCHAR(64)',  NOTNULL => 1},
      title            => {TYPE => 'VARCHAR(255)', NOTNULL => 1},
      summary          => {TYPE => 'MEDIUMTEXT',   NOTNULL => 1, DEFAULT => "''"},
      measurement_plan => {TYPE => 'MEDIUMTEXT',   NOTNULL => 1, DEFAULT => "''"},

      # The number of bugs the theme was uploaded with. Bugs deleted later
      # leave signalboard_run_bugs, so redaction can't count those rows.
      bug_count => {TYPE => 'INT3', NOTNULL => 1},
    ],
    INDEXES => [
      signalboard_themes_run_slug_idx =>
        {FIELDS => ['run_id', 'slug'], TYPE => 'UNIQUE'},
    ],
  };

  # Every bug a run considered, once. A bug with no theme is unclassified.
  $schema->{signalboard_run_bugs} = {
    FIELDS => [
      run_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'signalboard_runs', COLUMN => 'id', DELETE => 'CASCADE'}
      },
      bug_id => {
        TYPE       => 'INT3',
        NOTNULL    => 1,
        REFERENCES => {TABLE => 'bugs', COLUMN => 'bug_id', DELETE => 'CASCADE'}
      },
      theme_id => {
        TYPE       => 'INT3',
        REFERENCES =>
          {TABLE => 'signalboard_themes', COLUMN => 'id', DELETE => 'CASCADE'}
      },
    ],
    INDEXES => [
      signalboard_run_bugs_run_bug_idx =>
        {FIELDS => ['run_id', 'bug_id'], TYPE => 'UNIQUE'},
      signalboard_run_bugs_bug_idx => ['bug_id'],
    ],
  };
}

sub config_add_panels {
  my ($self, $args) = @_;
  $args->{panel_modules}->{Signalboard}
    = 'Bugzilla::Extension::Signalboard::Config';
}

__PACKAGE__->NAME;
