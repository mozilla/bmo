# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# What one viewer sees of Signalboard runs: only the bugs they can see, and
# counts and weights computed from those bugs alone. Never cache these across
# users.
#
# A bug's weight comes from its current severity, through the
# signalboard_severity_weights param, and is 0 once the bug is closed, so
# fixing bugs lowers a theme's weight. Severities the param doesn't list
# weigh 0.

package Bugzilla::Extension::Signalboard::Stats;

use 5.10.1;
use strict;
use warnings;

use Bugzilla::Bug;
use Bugzilla::Extension::Signalboard::TrackedComponent;

use JSON::MaybeXS qw(decode_json);

sub severity_weights {
  return Bugzilla->request_cache->{signalboard_severity_weights}
    //= decode_json(Bugzilla->params->{signalboard_severity_weights});
}

sub bug_weight {
  my ($bug) = @_;
  return 0 if !$bug->isopened;
  return severity_weights()->{$bug->bug_severity} // 0;
}

# The tracked components in products $user can see.
sub visible_tracked {
  my ($user) = @_;
  return [grep { $user->can_see_product($_->component->product->name) }
      Bugzilla::Extension::Signalboard::TrackedComponent->get_all];
}

# The run's bugs that $user can see, as [{bug => Bugzilla::Bug, theme_id}],
# by bug id.
sub visible_bugs {
  my ($run, $user) = @_;
  my %theme_of = map { $_->{bug_id} => $_->{theme_id} } @{$run->bug_rows};
  my $visible  = $user->visible_bugs([keys %theme_of]);
  return [map { {bug => $_, theme_id => $theme_of{$_->id}} }
    sort { $a->id <=> $b->id } @{Bugzilla::Bug->new_from_list($visible)}];
}

# Counts for a list of bugs: bug_count, open_count, weight and, for open bugs,
# the number at each severity.
sub summarize {
  my ($bugs) = @_;
  my %summary
    = (bug_count => scalar @$bugs, open_count => 0, weight => 0, severity => {});
  foreach my $bug (@$bugs) {
    next if !$bug->isopened;
    $summary{open_count}++;
    $summary{severity}{$bug->bug_severity}++;
    $summary{weight} += bug_weight($bug);
  }
  return \%summary;
}

# The run's themes that $user can see at least one bug of, each as
# {theme => Theme, bugs => [Bugzilla::Bug], redacted, %summary}, heaviest
# first. redacted is true when $user can't see every bug of the theme, whose
# text may then describe those bugs. The unclassified bugs are returned
# separately, with their own summary.
sub themes {
  my ($run, $user) = @_;

  my %bugs_of;
  push @{$bugs_of{$_->{theme_id} // ''}}, $_->{bug}
    foreach @{visible_bugs($run, $user)};

  my %total;
  $total{$_->{theme_id}}++
    foreach grep { defined $_->{theme_id} } @{$run->bug_rows};

  my @themes;
  foreach my $theme (@{$run->themes}) {
    my $bugs = $bugs_of{$theme->id} || next;
    push @themes,
      {
      theme    => $theme,
      bugs     => $bugs,
      redacted => @$bugs < $total{$theme->id},
      %{summarize($bugs)}
      };
  }

  my $unclassified = $bugs_of{''} // [];
  return ([sort _by_weight @themes],
    {bugs => $unclassified, %{summarize($unclassified)}});
}

# Every tracked component with a run, as {tracked => TrackedComponent, run,
# %summary} over all the run's bugs $user can see, heaviest first.
sub rank_components {
  my ($user) = @_;
  my @ranked;
  foreach my $tracked (@{visible_tracked($user)}) {
    my $run  = $tracked->latest_run || next;
    my @bugs = map { $_->{bug} } @{visible_bugs($run, $user)};
    next if !@bugs;
    push @ranked, {tracked => $tracked, run => $run, %{summarize(\@bugs)}};
  }
  return [sort _by_weight @ranked];
}

# The themes of every tracked component's current run, as
# {tracked => TrackedComponent, theme => Theme, %summary}, heaviest first.
sub rank_themes {
  my ($user) = @_;
  my @ranked;
  foreach my $tracked (@{visible_tracked($user)}) {
    my $run = $tracked->latest_run || next;
    my ($themes) = themes($run, $user);
    push @ranked, map { +{ %$_, tracked => $tracked } } @$themes;
  }
  return [sort _by_weight @ranked];
}

# Heaviest first, then most open bugs, then by id for a stable order.
sub _by_weight {
  return
       $b->{weight}     <=> $a->{weight}
    || $b->{open_count} <=> $a->{open_count}
    || _id($a)          <=> _id($b);
}

sub _id {
  my ($entry) = @_;
  return ($entry->{theme} // $entry->{tracked})->id;
}

1;
