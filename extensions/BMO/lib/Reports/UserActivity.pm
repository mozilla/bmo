# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::BMO::Reports::UserActivity;

use 5.10.1;
use strict;
use warnings;

use Bugzilla::Error;
use Bugzilla::FlagActivity;
use Bugzilla::User;
use Bugzilla::Util qw(trim);
use Bugzilla::Util::DateTime;
use DateTime;

sub report {
  my ($vars) = @_;
  my $dbh    = Bugzilla->dbh;
  my $input  = Bugzilla->input_params;

  my @who    = ();
  my $from   = trim($input->{'from'} || '');
  my $to     = trim($input->{'to'} || '');
  my $action = $input->{'action'} || '';

  # fix non-breaking hyphens
  $from =~ s/\N{U+2011}/-/g;
  $to =~ s/\N{U+2011}/-/g;

  if ($from eq '') {
    my $dt = DateTime->now(time_zone => Bugzilla->user->timezone)
      ->subtract('weeks' => 1);
    $from = $dt->ymd('-');
  }
  if ($to eq '') {
    my $dt = DateTime->now(time_zone => Bugzilla->user->timezone);
    $to = $dt->ymd('-');
  }

  if ($action eq 'run') {
    if (!exists $input->{'who'} || $input->{'who'} eq '') {
      ThrowUserError('user_activity_missing_username');
    }
    Bugzilla::User::match_field({'who' => {'type' => 'multi'}});

    $from = string_to_datetime($from)->ymd();
    $to   = string_to_datetime($to)->ymd();

    @who = ref $input->{'who'} ? @{$input->{'who'}} : ($input->{'who'});

    if (!@who) {
      my $template = Bugzilla->template;
      my $cgi      = Bugzilla->cgi;
      my $vars     = {};
      $vars->{'script'}        = $cgi->url(-relative => 1);
      $vars->{'fields'}        = {};
      $vars->{'matches'}       = [];
      $vars->{'matchsuccess'}  = 0;
      $vars->{'matchmultiple'} = 1;
      print $cgi->header();
      $template->process("global/confirm-user-match.html.tmpl", $vars)
        || ThrowTemplateError($template->error());
      exit;
    }

    my $activity = activity({
      who                     => \@who,
      from                    => _user_day_to_utc($from),
      to                      => _user_day_to_utc($to, 1),
      group                   => $input->{'group'},
      debug                   => $input->{'debug'},
      with_attachment_details => 1,
    });

    $vars->{'incomplete_data'} = $activity->{incomplete_data};
    $vars->{'operations'}      = $activity->{operations};
    $vars->{'bug_ids'}         = $activity->{bug_ids};
    $vars->{'debug_sql'}       = $activity->{debug_sql};
  }

  $vars->{'action'}    = $action;
  $vars->{'who'}       = join(',', @who);
  $vars->{'who_count'} = scalar @who;
  $vars->{'from'}      = $from;
  $vars->{'to'}        = $to;
  $vars->{'group'}     = $input->{'group'};
}

# The start, or end, of a day in the user's timezone, in UTC.
sub _user_day_to_utc {
  my ($ymd, $end_of_day) = @_;
  my ($year, $month, $day) = split /-/, $ymd;
  my $date = DateTime->new(year => $year, month => $month, day => $day);
  $date->add(days => 1) if $end_of_day;

  # On some daylight saving changes midnight does not exist, and the day
  # starts at the first valid hour. A time zone can skip a whole day, which
  # then starts with the next one.
  my $dt;
  while (!$dt) {
    foreach my $hour (0 .. 23) {
      $dt = eval {
        DateTime->new(
          year      => $date->year,
          month     => $date->month,
          day       => $date->day,
          hour      => $hour,
          time_zone => Bugzilla->user->timezone,
        );
      };
      last if $dt;
    }
    $date->add(days => 1) if !$dt;
  }

  $dt->set_time_zone('UTC');
  $dt->subtract(seconds => 1) if $end_of_day;
  return $dt->ymd() . ' ' . $dt->hms();
}

# Activity by the given logins between two UTC datetimes, both inclusive,
# filtered by what the current user can see.
# Grouped into operations by bug when group is 'bug', otherwise by request.
# Changes carry attachment objects only when with_attachment_details is true.
sub activity {
  my ($args) = @_;
  my $dbh = Bugzilla->dbh;
  my @who = @{$args->{who}};

  my ($activity_joins,      $activity_where)      = ('', '');
  my ($attachments_joins,   $attachments_where)   = ('', '');
  my ($tags_activity_joins, $tags_activity_where) = ('', '');
  my ($flag_activity_joins, $flag_activity_where) = ('', '');
  if (Bugzilla->params->{"insidergroup"}
    && !Bugzilla->user->in_group(Bugzilla->params->{'insidergroup'}))
  {
    $activity_joins = "LEFT JOIN attachments
                     ON attachments.attach_id = bugs_activity.attach_id";
    $activity_where    = "AND COALESCE(attachments.isprivate, 0) = 0";
    $attachments_where = $activity_where;

    $flag_activity_joins = "LEFT JOIN attachments
                     ON attachments.attach_id = fsa.attachment_id";
    $flag_activity_where = $activity_where;

    $tags_activity_joins = 'LEFT JOIN longdescs
              ON longdescs_tags_activity.comment_id = longdescs.comment_id';
    $tags_activity_where = 'AND COALESCE(longdescs.isprivate, 0) = 0';
  }

  my $who_bits = join(',', ('?') x @who);

  my @params;
  for (1 .. 6) {
    push @params, @who;
    push @params, ($args->{from}, $args->{to});
  }

  my $order
    = ($args->{group} && $args->{group} eq 'bug')
    ? 'bug_id, bug_when'
    : 'bug_when';

  my $comment_filter = '';
  if (!Bugzilla->user->is_insider) {
    $comment_filter = 'AND longdescs.isprivate = 0';
  }

  # Flag changes are in flag_activity, older ones in bugs_activity. CHAR(63)
  # is a question mark: a literal one would be taken for a placeholder by
  # the debug output below.
  my $flag_newer = Bugzilla::FlagActivity->after_cutoff_sql('fsa');
  my $ba_before_cutoff
    = Bugzilla::FlagActivity->bugs_activity_before_cutoff_sql('bugs_activity');
  my $flag_last        = Bugzilla::FlagActivity->last_of_request_sql('fsa');
  my $flag_prev_id     = Bugzilla::FlagActivity->previous_id_sql('fsa');
  my $flag_removed_req = $dbh->sql_string_concat('ft.name', 'prev.status', q{'('},
    'preq.login_name', q{')'});
  my $flag_removed = $dbh->sql_string_concat('ft.name', 'prev.status');
  my $flag_added_req
    = $dbh->sql_string_concat('ft.name', 'fsa.status', q{'('}, 'req.login_name',
    q{')'});
  my $flag_added = $dbh->sql_string_concat('ft.name', 'fsa.status');
  my $query      = "
      SELECT
                 fielddefs.name,
                 bugs_activity.bug_id,
                 bugs_activity.attach_id,
                 "
    . $dbh->sql_date_format('bugs_activity.bug_when', '%Y-%m-%d %H:%i:%s')
    . " AS ts,
                 bugs_activity.removed,
                 bugs_activity.added,
                 profiles.login_name,
                 bugs_activity.comment_id,
                 bugs_activity.bug_when
            FROM bugs_activity
                 $activity_joins
       LEFT JOIN fielddefs
              ON bugs_activity.fieldid = fielddefs.id
      INNER JOIN profiles
              ON profiles.userid = bugs_activity.who
           WHERE profiles.login_name IN ($who_bits)
                 AND bugs_activity.bug_when >= ?
                 AND bugs_activity.bug_when <= ?
                 AND $ba_before_cutoff
                 $activity_where

      UNION ALL

      SELECT
                 'flagtypes.name' AS name,
                 fsa.bug_id,
                 fsa.attachment_id AS attach_id,
                 "
    . $dbh->sql_date_format('fsa.flag_when', '%Y-%m-%d %H:%i:%s') . " AS ts,
                 CASE WHEN prev.id IS NULL THEN ''
                      WHEN prev.status = CHAR(63) AND preq.login_name IS NOT NULL
                           THEN $flag_removed_req
                      ELSE $flag_removed
                 END AS removed,
                 CASE WHEN fsa.status = 'X' THEN ''
                      WHEN fsa.status = CHAR(63) AND req.login_name IS NOT NULL
                           THEN $flag_added_req
                      ELSE $flag_added
                 END AS added,
                 profiles.login_name,
                 NULL AS comment_id,
                 fsa.flag_when AS bug_when
            FROM flag_activity fsa
                 $flag_activity_joins
      INNER JOIN flagtypes ft
              ON ft.id = fsa.type_id
      INNER JOIN profiles
              ON profiles.userid = fsa.who
       LEFT JOIN profiles req
              ON req.userid = fsa.requestee_id
       LEFT JOIN flag_activity prev
              ON prev.id = $flag_prev_id
       LEFT JOIN profiles preq
              ON preq.userid = prev.requestee_id
           WHERE profiles.login_name IN ($who_bits)
                 AND fsa.flag_when >= ?
                 AND fsa.flag_when <= ?
                 AND $flag_newer
                 AND $flag_last
                 $flag_activity_where

      UNION ALL

      SELECT
                 'comment_tag' AS name,
                 longdescs_tags_activity.bug_id,
                 NULL as attach_id,
                 "
    . $dbh->sql_date_format('longdescs_tags_activity.bug_when',
    '%Y-%m-%d %H:%i:%s')
    . " AS bug_when,
                 longdescs_tags_activity.removed,
                 longdescs_tags_activity.added,
                 profiles.login_name,
                 longdescs_tags_activity.comment_id,
                 longdescs_tags_activity.bug_when
            FROM longdescs_tags_activity
                 $tags_activity_joins
      INNER JOIN profiles
              ON profiles.userid = longdescs_tags_activity.who
           WHERE profiles.login_name IN ($who_bits)
                 AND longdescs_tags_activity.bug_when >= ?
                 AND longdescs_tags_activity.bug_when <= ?
                $tags_activity_where

      UNION ALL

      SELECT
                 'bug_id' AS name,
                 bugs.bug_id,
                 NULL AS attach_id,
                 "
    . $dbh->sql_date_format('bugs.creation_ts', '%Y-%m-%d %H:%i:%s') . " AS ts,
                 '(new bug)' AS removed,
                 bugs.short_desc AS added,
                 profiles.login_name,
                 NULL AS comment_id,
                 bugs.creation_ts AS bug_when
            FROM bugs
      INNER JOIN profiles
              ON profiles.userid = bugs.reporter
           WHERE profiles.login_name IN ($who_bits)
                 AND bugs.creation_ts >= ?
                 AND bugs.creation_ts <= ?

      UNION ALL

      SELECT
                 'longdesc' AS name,
                 longdescs.bug_id,
                 NULL AS attach_id,
                 DATE_FORMAT(longdescs.bug_when, '%Y-%m-%d %H:%i:%s') AS ts,
                 '' AS removed,
                 '' AS added,
                 profiles.login_name,
                 longdescs.comment_id AS comment_id,
                 longdescs.bug_when
            FROM longdescs
      INNER JOIN profiles
              ON profiles.userid = longdescs.who
           WHERE profiles.login_name IN ($who_bits)
                 AND longdescs.bug_when >= ?
                 AND longdescs.bug_when <= ?
                 $comment_filter

      UNION ALL

      SELECT
                 'attachments.description' AS name,
                 attachments.bug_id,
                 attachments.attach_id,
                 "
    . $dbh->sql_date_format('attachments.creation_ts', '%Y-%m-%d %H:%i:%s')
    . " AS ts,
                 '(new attachment)' AS removed,
                 attachments.description AS added,
                 profiles.login_name,
                 NULL AS comment_id,
                 attachments.creation_ts AS bug_when
            FROM attachments
      INNER JOIN profiles
              ON profiles.userid = attachments.submitter_id
           WHERE profiles.login_name IN ($who_bits)
                 AND attachments.creation_ts >= ?
                 AND attachments.creation_ts <= ?
                 $attachments_where

        ORDER BY $order ";

  my $list = $dbh->selectall_arrayref($query, undef, @params);

  my $debug_sql;
  if ($args->{debug}) {
    $debug_sql = $query;
    foreach my $param (@params) {
      $debug_sql =~ s/\?/$dbh->quote($param)/e;
    }
  }

  my %comments = map { $_->id => $_ }
    @{Bugzilla::Comment->new_from_list([grep {$_} map { $_->[7] } @$list])};
  if (%comments) {
    my $ids = join(',', keys %comments);
    my $counts = $dbh->selectall_arrayref(
      "SELECT c.comment_id,
              (SELECT COUNT(*) FROM longdescs p
                WHERE p.bug_id = c.bug_id AND p.comment_id < c.comment_id)
         FROM longdescs c
        WHERE c.comment_id IN ($ids)"
    );
    $comments{$_->[0]}{count} = $_->[1] foreach @$counts;
  }

  my @operations;
  my $operation       = {};
  my $changes         = [];
  my $incomplete_data = 0;
  my %bug_ids;

  foreach my $entry (@$list) {
    my ($fieldname, $bugid, $attachid, $when, $removed, $added, $who, $comment_id)
      = @$entry;
    my %change;
    my $activity_visible = 1;

    next unless Bugzilla->user->can_see_bug($bugid);

    # A flag created and cleared in one request changed nothing.
    next if $fieldname eq 'flagtypes.name' && $removed eq $added;

    # check if the user should see this field's activity
    if ( $fieldname eq 'remaining_time'
      || $fieldname eq 'estimated_time'
      || $fieldname eq 'work_time'
      || $fieldname eq 'deadline')
    {
      $activity_visible = Bugzilla->user->is_timetracker;
    }
    elsif ($fieldname eq 'longdescs.isprivate'
      && !Bugzilla->user->is_insider
      && $added)
    {
      $activity_visible = 0;
    }
    else {
      $activity_visible = 1;
    }

    if ($activity_visible) {

      # Check for the results of an old Bugzilla data corruption bug
      if ( ($added eq '?' && $removed eq '?')
        || ($added =~ /^\? / || $removed =~ /^\? /))
      {
        $incomplete_data = 1;
      }

      # Start a new changeset if required (depends on the grouping type)
      my $is_new_changeset;
      if ($order eq 'bug_when') {
        $is_new_changeset
          = $operation->{'who'}
          && ($who ne $operation->{'who'}
          || $when ne $operation->{'when'}
          || $bugid != $operation->{'bug'});
      }
      else {
        $is_new_changeset = $operation->{'bug'} && $bugid != $operation->{'bug'};
      }
      if ($is_new_changeset) {
        $operation->{'changes'} = $changes;
        push(@operations, $operation);
        $operation = {};
        $changes   = [];
      }

      $bug_ids{$bugid} = 1;

      $operation->{'bug'}  = $bugid;
      $operation->{'who'}  = $who;
      $operation->{'when'} = $when;

      $change{'fieldname'} = $fieldname;
      $change{'attachid'}  = $attachid;
      $change{'removed'}   = $removed;
      $change{'added'}     = $added;
      $change{'when'}      = $when;

      if ($comment_id) {
        $change{'comment'} = $comments{$comment_id};
        next if $change{'comment'}->count == 0;
      }

      if ($attachid && $args->{with_attachment_details}) {
        $change{'attach'} = Bugzilla::Attachment->new($attachid);
      }

      push(@$changes, \%change);
    }
  }

  if ($operation->{'who'}) {
    $operation->{'changes'} = $changes;
    push(@operations, $operation);
  }

  my @bug_ids = sort { $a <=> $b } keys %bug_ids;
  return {
    operations      => \@operations,
    incomplete_data => $incomplete_data,
    bug_ids         => \@bug_ids,
    debug_sql       => $debug_sql,
  };
}

1;
