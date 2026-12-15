# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# The Signalboard REST API. Anyone may read; tracking components and
# uploading runs needs membership in the signalboard_group param's group.
# Every read shows only the bugs the caller can see, and counts and weights
# from those bugs alone.

package Bugzilla::Extension::Signalboard::API::V1::Signalboard;

use 5.10.1;
use Mojo::Base qw( Mojolicious::Controller );

use Bugzilla;
use Bugzilla::Component;
use Bugzilla::Constants;
use Bugzilla::Error;
use Bugzilla::Extension::Signalboard::Run;
use Bugzilla::Extension::Signalboard::Stats;
use Bugzilla::Extension::Signalboard::TrackedComponent;
use Bugzilla::Product;
use Bugzilla::API::V1::Util
  qw(coerce_booleans merge_request_params render_options);

sub setup_routes {
  my ($class, $r) = @_;
  my $to = 'Signalboard::API::V1::Signalboard#';
  my @id = (id => qr/\d+/);

  my %allow;
  foreach my $route (
    [GET    => '/signalboard/component'            => 'list_components'],
    [POST   => '/signalboard/component'            => 'track_component'],
    [DELETE => '/signalboard/component/:id'        => 'untrack_component'],
    [POST   => '/signalboard/component/:id/run'    => 'upload_run'],
    [GET    => '/signalboard/component/:id/themes' => 'themes'],
    [GET    => '/signalboard/component/:id/bugs'   => 'bugs'],
    [GET    => '/signalboard/rank'                 => 'rank'],
    )
  {
    my ($method, $path, $action) = @$route;
    $r->any([$method] => $path => [@id])->to($to . $action);
    push @{$allow{$path}}, $method;
  }

  # CORS preflight, for cross-origin API key, JSON and DELETE requests.
  $r->options($_ => [@id])
    ->to(cb => \&render_options, allow => join(', ', @{$allow{$_}}))
    foreach keys %allow;
}

# GET /signalboard/component
#
# The tracked components, with their current run, if any.
sub list_components {
  my ($self) = @_;
  my $user = $self->_user;
  return $self->render(
    json => [
      map { _component_to_hash($_) }
        @{Bugzilla::Extension::Signalboard::Stats::visible_tracked($user)}
    ]
  );
}

# POST /signalboard/component
#
# Starts tracking a component. Params: product, component.
sub track_component {
  my ($self) = @_;
  my $user = $self->_writer || return;

  my ($params, $error, $vars) = merge_request_params($self);
  return $self->user_error($error, $vars) if $error;

  my $product
    = Bugzilla::Product->check({name => $params->{product}, cache => 1});
  my $component = Bugzilla::Component->check(
    {name => $params->{component}, product => $product, cache => 1});
  my $tracked = Bugzilla::Extension::Signalboard::TrackedComponent->create(
    {component_id => $component->id, creator_id => $user->id});

  return $self->render(json => _component_to_hash($tracked));
}

# DELETE /signalboard/component/<id>
#
# Stops tracking a component, deleting all of its runs.
sub untrack_component {
  my ($self)  = @_;
  my $user    = $self->_writer || return;
  my $tracked = $self->_tracked($user);
  $tracked->remove_from_db();
  return $self->render(json => {id => $tracked->id});
}

# POST /signalboard/component/<id>/run
#
# Uploads a run, which becomes the component's current one. Params: source,
# themes => [{slug, title, summary, measurement_plan, bugs => [ids]}],
# unclassified => [ids]. See Run->create_from_report for the rules.
sub upload_run {
  my ($self)  = @_;
  my $user    = $self->_writer || return;
  my $tracked = $self->_tracked($user);

  my ($params, $error, $vars) = merge_request_params($self, ['unclassified']);
  return $self->user_error($error, $vars) if $error;

  my $run = Bugzilla::Extension::Signalboard::Run->create_from_report({
    tracked_component => $tracked,
    creator           => $user,
    source            => $params->{source},
    themes            => $params->{themes},
    unclassified      => $params->{unclassified},
  });

  return $self->render(json => _run_to_hash($run));
}

# GET /signalboard/component/<id>/themes
#
# The current run's themes, heaviest first, and its unclassified bugs.
sub themes {
  my ($self)  = @_;
  my $user    = $self->_user;
  my $tracked = $self->_tracked($user);
  my $run     = $tracked->latest_run;

  my ($themes, $unclassified)
    = $run
    ? Bugzilla::Extension::Signalboard::Stats::themes($run, $user)
    : ([], undef);

  return $self->render(
    json => {
      run          => $run ? _run_to_hash($run) : undef,
      themes       => [map { _theme_to_hash($_) } @$themes],
      unclassified => $unclassified
      ? {
        %{_summary_to_hash($unclassified)},
        bugs => [map { $_->id } @{$unclassified->{bugs}}]
        }
      : undef,
    }
  );
}

# GET /signalboard/component/<id>/bugs
#
# The current run's bugs, by id. Optional filters: theme (a slug), severity
# (one or more), unclassified (only bugs in no theme).
sub bugs {
  my ($self)  = @_;
  my $user    = $self->_user;
  my $tracked = $self->_tracked($user);

  my ($params, $error, $vars) = merge_request_params($self, ['severity']);
  return $self->user_error($error, $vars) if $error;
  my $type_error = coerce_booleans($params, 'unclassified');
  return $self->user_error('invalid_params', {type_error => $type_error})
    if $type_error;

  my $run = $tracked->latest_run
    || return $self->render(json => {run => undef, bugs => []});

  my %slug_of  = map { $_->id => $_->slug } @{$run->themes};
  my $theme    = $params->{theme};
  my %severity = map { $_ => 1 } @{$params->{severity} // []};

  my @bugs
    = grep { !defined $theme || ($slug_of{$_->{theme_id} // ''} // '') eq $theme }
    grep   { !$params->{unclassified} || !defined $_->{theme_id} }
    grep   { !%severity               || $severity{$_->{bug}->bug_severity} }
    @{Bugzilla::Extension::Signalboard::Stats::visible_bugs($run, $user)};

  return $self->render(
    json => {
      run  => _run_to_hash($run),
      bugs => [map { _bug_to_hash($_->{bug}, $slug_of{$_->{theme_id} // ''}) } @bugs],
    }
  );
}

# GET /signalboard/rank
#
# Tracked components, heaviest first; with themes=true, the themes of every
# component's current run instead.
sub rank {
  my ($self) = @_;
  my $user = $self->_user;

  my ($params, $error, $vars) = merge_request_params($self);
  return $self->user_error($error, $vars) if $error;
  my $type_error = coerce_booleans($params, 'themes');
  return $self->user_error('invalid_params', {type_error => $type_error})
    if $type_error;

  if ($params->{themes}) {
    return $self->render(
      json => [
        map { +{ %{_theme_to_hash($_)}, %{_component_names($_->{tracked})} } }
          @{Bugzilla::Extension::Signalboard::Stats::rank_themes($user)}
      ]
    );
  }

  return $self->render(
    json => [
      map { +{ %{_component_to_hash($_->{tracked})}, %{_summary_to_hash($_)} } }
        @{Bugzilla::Extension::Signalboard::Stats::rank_components($user)}
    ]
  );
}

#
# Helpers
#

sub _user {
  my ($self) = @_;
  Bugzilla->usage_mode(USAGE_MODE_MOJO_REST);
  return $self->bugzilla->login;
}

# The logged-in member of the signalboard_group, or undef after rendering
# an error.
sub _writer {
  my ($self) = @_;
  my $user = $self->_user;
  if (!$user->id) {
    $self->user_error('login_required');
    return undef;
  }
  my $group = Bugzilla->params->{signalboard_group};
  if (!$group || !$user->in_group($group)) {
    $self->user_error('auth_failure',
      {group => $group, action => 'modify', object => 'signalboard'});
    return undef;
  }
  return $user;
}

# The tracked component named by the id in the path. A component in a
# product the user can't see is reported as not tracked.
sub _tracked {
  my ($self, $user) = @_;
  my $tracked
    = Bugzilla::Extension::Signalboard::TrackedComponent->new($self->param('id'));
  ThrowUserError('signalboard_component_not_tracked', {id => $self->param('id')})
    if !$tracked || !$user->can_see_product($tracked->component->product->name);
  return $tracked;
}

sub _component_names {
  my ($tracked) = @_;
  my $component = $tracked->component;
  return {product => $component->product->name, component => $component->name};
}

sub _component_to_hash {
  my ($tracked) = @_;
  my $run = $tracked->latest_run;
  return {
    id => $tracked->id,
    %{_component_names($tracked)}, current_run => $run ? _run_to_hash($run) : undef,
  };
}

sub _run_to_hash {
  my ($run) = @_;
  return {
    id            => $run->id,
    creation_time => Bugzilla::API::V1::Util->type('dateTime', $run->creation_ts),
    creator       => Bugzilla::API::V1::Util->type('email', $run->creator->login),
    source        => $run->source,
  };
}

sub _summary_to_hash {
  my ($summary) = @_;
  return {
    bug_count  => $summary->{bug_count},
    open_count => $summary->{open_count},
    weight     => 0 + $summary->{weight},
    severity   => $summary->{severity},
  };
}

sub _theme_to_hash {
  my ($entry)  = @_;
  my $theme    = $entry->{theme};
  my $redacted = $entry->{redacted};
  return {
    slug             => $theme->slug,
    title            => $redacted ? undef : $theme->title,
    summary          => $redacted ? undef : $theme->summary,
    measurement_plan => $redacted ? undef : $theme->measurement_plan,
    redacted         => Bugzilla::API::V1::Util->type('boolean', $redacted),
    %{_summary_to_hash($entry)}, bugs => [map { $_->id } @{$entry->{bugs}}],
  };
}

sub _bug_to_hash {
  my ($bug, $theme_slug) = @_;
  return {
    id         => $bug->id,
    summary    => $bug->short_desc,
    status     => $bug->bug_status,
    resolution => $bug->resolution,
    severity   => $bug->bug_severity,
    weight     => 0 + Bugzilla::Extension::Signalboard::Stats::bug_weight($bug),
    theme      => $theme_slug,
  };
}

1;
