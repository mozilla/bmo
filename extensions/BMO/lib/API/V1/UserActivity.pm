# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::BMO::API::V1::UserActivity;

use 5.10.1;
use Mojo::Base qw( Mojolicious::Controller );

use Bugzilla::API::V1::Bug;
use Bugzilla::Constants;
use Bugzilla::Error;
use Bugzilla::Extension::BMO::Reports::UserActivity;
use Bugzilla::User;

use Date::Parse qw(str2time);
use DateTime;

use constant MAX_RANGE_DAYS => 365;

sub setup_routes {
  my ($class, $r) = @_;
  my $routes
    = $r->under('/' => sub { Bugzilla->usage_mode(USAGE_MODE_MOJO_REST); });
  $routes->get('/bmo/user_activity')
    ->to('BMO::API::V1::UserActivity#user_activity', api_key_scope => 'bug.read');
  $routes->options('/bmo/user_activity')->to('V1::Bug#options', allow => 'GET');
}

sub user_activity {
  my ($self) = @_;
  $self->bugzilla->login(LOGIN_REQUIRED);

  my @who = grep {length} map { split /\s*,\s*/ } @{$self->every_param('who')};
  @who || return $self->code_error('param_required',
    {function => 'bmo/user_activity', param => 'who'});

  my $from = $self->param('from') // '';
  $from ne '' || return $self->code_error('param_required',
    {function => 'bmo/user_activity', param => 'from'});
  $from = _datetime_param($from);
  my $to   = _datetime_param($self->param('to'),   time());
  ThrowUserError('date_range_too_large', {max_days => MAX_RANGE_DAYS})
    if $to->epoch - $from->epoch > MAX_RANGE_DAYS * 86400;

  @who = map { Bugzilla::User->check({name => $_})->login } @who;

  Bugzilla->switch_to_shadow_db();

  my $activity = Bugzilla::Extension::BMO::Reports::UserActivity::activity({
    who  => \@who,
    from => $from->strftime('%Y-%m-%d %H:%M:%S'),
    to   => $to->strftime('%Y-%m-%d %H:%M:%S'),
  });

  my $api = 'Bugzilla::API::V1::Bug';
  my @operations;
  foreach my $operation (@{$activity->{operations}}) {
    my @changes = map {
      {
        fieldname => $_->{fieldname},
        attachid  => $_->{attachid},
        comment   => $_->{comment},
        removed   => $_->{removed},
        added     => $_->{added},
      }
    } @{$operation->{changes}};

    my $item = $api->changeset_to_hash({
      when    => $operation->{when},
      who     => $operation->{who},
      changes => \@changes,
    });
    $item->{bug_id} = $api->type('int', $operation->{bug});
    push @operations, $item;
  }

  return $self->render(status => 200, json => {operations => \@operations});
}

# Datetimes without a timezone are UTC.
sub _datetime_param {
  my ($value, $default) = @_;
  my $epoch = $default;
  if (defined $value && $value ne '') {
    $epoch = str2time($value, 'UTC');
    ThrowUserError('illegal_date', {date => $value}) if !defined $epoch;
  }
  return DateTime->from_epoch(epoch => int($epoch));
}

1;
