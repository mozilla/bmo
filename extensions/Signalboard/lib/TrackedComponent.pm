# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# A component whose bugs Signalboard groups into themes.

package Bugzilla::Extension::Signalboard::TrackedComponent;

use 5.10.1;
use strict;
use warnings;

use base qw(Bugzilla::Object);

use Bugzilla::Component;
use Bugzilla::Error;
use Bugzilla::Extension::Signalboard::Run;
use Bugzilla::User;

use constant DB_TABLE   => 'signalboard_components';
use constant NAME_FIELD => 'id';
use constant LIST_ORDER => 'id';

use constant DB_COLUMNS => qw(
  id
  component_id
  creator_id
  creation_ts
);

use constant UPDATE_COLUMNS => ();

use constant VALIDATORS => {
  component_id => \&_check_component_id,
  creator_id   => \&_check_creator_id,
  creation_ts  => \&_check_creation_ts,
};

# The tracked component for a Bugzilla::Component, or undef.
sub for_component {
  my ($class, $component) = @_;
  return $class->match({component_id => $component->id})->[0];
}

sub component_id { return $_[0]->{component_id}; }
sub creator_id   { return $_[0]->{creator_id}; }
sub creation_ts  { return $_[0]->{creation_ts}; }

sub component {
  my ($self) = @_;
  return $self->{component}
    //= Bugzilla::Component->new({id => $self->component_id, cache => 1});
}

sub creator {
  my ($self) = @_;
  return $self->{creator}
    //= Bugzilla::User->new({id => $self->creator_id, cache => 1});
}

# The newest run, which is the current one, or undef before the first upload.
sub latest_run {
  my ($self) = @_;
  return $self->{latest_run} if exists $self->{latest_run};
  my ($run_id)
    = Bugzilla->dbh->selectrow_array(
    'SELECT MAX(id) FROM signalboard_runs WHERE tracked_component_id = ?',
    undef, $self->id);
  return $self->{latest_run}
    = $run_id ? Bugzilla::Extension::Signalboard::Run->new($run_id) : undef;
}

sub _check_component_id {
  my ($invocant, $component_id) = @_;
  my $component = Bugzilla::Component->check({id => $component_id});
  ThrowUserError('signalboard_component_already_tracked',
    {component => $component})
    if $invocant->for_component($component);
  return $component->id;
}

sub _check_creator_id {
  my ($invocant, $creator_id) = @_;
  return Bugzilla::User->check({id => $creator_id})->id;
}

sub _check_creation_ts {
  return Bugzilla->dbh->selectrow_array('SELECT LOCALTIMESTAMP(0)');
}

1;
