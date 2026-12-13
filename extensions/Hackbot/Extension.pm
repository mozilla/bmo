# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Hackbot;

use 5.10.1;
use strict;
use warnings;

use parent qw(Bugzilla::Extension);

use Bugzilla;
use Bugzilla::Extension::Hackbot::BugRuns;
use Bugzilla::Extension::Hackbot::Constants;
use Bugzilla::Extension::Hackbot::Feedback;
use Bugzilla::Extension::Hackbot::Metadata qw(parse_front_matter);
use Bugzilla::User;

our $VERSION = '1';

BEGIN {
  *Bugzilla::Comment::hackbot          = \&_comment_hackbot;
  *Bugzilla::Comment::hackbot_feedback = \&_comment_hackbot_feedback;
}

# The ID of the account named by the hackbot_user param, or 0 when it is unset
# or names nobody. Bugzilla::User::login_to_id doesn't cache a miss, and this
# runs for every comment that is read.
sub _hackbot_user_id {
  my $login = Bugzilla->params->{hackbot_user} or return 0;
  my $cache = Bugzilla->request_cache->{hackbot_user_ids} ||= {};
  return $cache->{$login} //= Bugzilla::User::login_to_id($login) || 0;
}

# Anyone can type a front matter block into a comment, so only the Hackbot
# account's comments are parsed, and only plain ones: the text of other types
# (attachments, duplicates) is formatted without the comment_body_full hook, so
# their block would stay visible. Returns the same list as parse_front_matter.
# A page reads each comment several times (header, badge, tags, text), so the
# result is kept on the comment for as long as its text is unchanged.
sub _parse_comment {
  my ($comment) = @_;
  my $user_id = _hackbot_user_id() or return;
  return if ($comment->{who} // 0) != $user_id || $comment->type;

  my $body   = $comment->body;
  my $parsed = $comment->{hackbot_front_matter};
  if (!$parsed || $parsed->[0] ne $body) {
    $parsed = $comment->{hackbot_front_matter} = [$body, parse_front_matter($body)];
  }
  return @$parsed[1 .. $#$parsed];
}

sub _comment_hackbot {
  my ($comment) = @_;
  my ($metadata) = _parse_comment($comment);
  return $metadata;
}

sub _comment_hackbot_feedback {
  my ($comment) = @_;
  return Bugzilla::Extension::Hackbot::Feedback->for_comment($comment);
}

sub comment_body_full {
  my ($self, $args) = @_;
  my (undef, $body) = _parse_comment($args->{comment});
  ${$args->{body}} = $body if defined $body;
}

sub config_add_panels {
  my ($self, $args) = @_;
  $args->{panel_modules}->{Hackbot} = 'Bugzilla::Extension::Hackbot::Config';
}

# Flag the bug page to include the (initially hidden) Hackbot runs module.
# Whether a bug has runs isn't known until the browser asks the API, so the
# module's JS reveals it only when there is something to show.
sub template_before_process {
  my ($self, $args) = @_;
  my $file = $args->{file};
  my $vars = $args->{vars};

  return unless $file =~ m{bug_modal/(?:header|edit)\.html\.tmpl$};

  # The feedback controls' script, for anyone who may be shown them.
  $vars->{hackbot_feedback} = 1
    if Bugzilla::Extension::Hackbot::Feedback->enabled
    && Bugzilla->user->id
    && _hackbot_user_id();

  return unless Bugzilla::Extension::Hackbot::BugRuns->enabled;
  return unless Bugzilla->user->in_group(HACKBOT_GROUP);

  my $bug = exists $vars->{bugs} ? $vars->{bugs}[0] : $vars->{bug};
  return unless $bug && $bug->id;

  $vars->{hackbot_runs} = 1;
}

__PACKAGE__->NAME;
