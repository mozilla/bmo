# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Hackbot::Feedback;

# Reader feedback on Hackbot comments: a Helpful or Not helpful rating, and
# comments made of free text and categories. BMO keeps none of it. It checks
# that the reader may give feedback, checks the request and forwards it to
# Hackbot, which stores it against the run and action that wrote the comment.

use 5.10.1;
use strict;
use warnings;

use Bugzilla;
use Bugzilla::Logging;
use Bugzilla::Util qw(trim);
use Bugzilla::Extension::Hackbot::Client;
use Bugzilla::Extension::Hackbot::Constants;

use JSON::MaybeXS ();

sub enabled {
  return Bugzilla->params->{hackbot_feedback_enabled};
}

# The categories offered for an agent's comments, as [{id, label}] in the order
# they are shown. An agent with none gets only the text field.
sub categories {
  my ($class, $agent) = @_;
  my $config = Bugzilla->request_cache->{hackbot_feedback_categories} //= do {
    my $value = eval {
      JSON::MaybeXS->new->decode(
        Bugzilla->params->{hackbot_feedback_categories} || '{}');
    };
    ref $value eq 'HASH' ? $value : {};
  };
  my $categories = $config->{$agent // ''};
  return ref $categories eq 'ARRAY' ? $categories : [];
}

# The error saying why $user can't rate $comment, or undef when they can. Apart
# from restricted ones, the rules match comment reactions. Checking that the
# user can see the bug and the comment is left to the caller, as it is for
# reactions.
sub cannot_rate {
  my ($class, $comment, $user) = @_;

  return 'hackbot_feedback_disabled'    unless $class->enabled;
  return 'login_required'               unless $user->id;
  return 'hackbot_feedback_not_hackbot' unless $comment->hackbot;

  # Feedback leaves Bugzilla for Hackbot, which only works on public bugs, so
  # none is taken where some people can't see it: a bug moved into a security
  # group after Hackbot commented, or a private comment.
  my $bug = $comment->bug;
  return 'hackbot_feedback_private'
    if $comment->is_private || @{$bug->groups_in};

  return 'hackbot_feedback_closed'
    if $bug->is_closed_for(HACKBOT_FEEDBACK_CLOSED_FOR);
  return 'hackbot_feedback_restricted'
    if $bug->restrict_comments
    && !$user->in_group(Bugzilla->params->{restrict_comments_group});

  return undef;
}

# What the bug page needs to draw the feedback controls on $comment for the
# current user, or undef when it shows none.
sub for_comment {
  my ($class, $comment) = @_;
  return undef if $class->cannot_rate($comment, Bugzilla->user);
  return {
    categories => $class->categories($comment->hackbot->{agent}),
    max_text   => HACKBOT_FEEDBACK_MAX_TEXT,
  };
}

# Checks the body of a rating: rating, which is helpful or not_helpful. Returns
# ({rating => ...}) or (undef, $error, $vars).
sub validate_rating {
  my ($class, $comment, $params) = @_;

  my $rating = $params->{rating} // '';
  return _invalid('rating', 'must be helpful or not_helpful')
    if ref $rating || !HACKBOT_FEEDBACK_RATINGS->{$rating};

  return ({rating => $rating});
}

# Checks the body of a comment: text and categories, at least one of them.
# Hackbot takes only text, so the categories' labels become its first line.
# Returns ({text => ...}) or (undef, $error, $vars).
sub validate_comment {
  my ($class, $comment, $params) = @_;

  my $chosen = $params->{categories} // [];
  return _invalid('categories', 'must be a list') unless ref $chosen eq 'ARRAY';
  my @known = @{$class->categories($comment->hackbot->{agent})};
  my %known = map { $_->{id} => 1 } @known;
  return _invalid('categories', 'contains an unknown category')
    if grep { !defined $_ || ref $_ || !$known{$_} } @$chosen;

  my $text = $params->{text} // '';
  return _invalid('text', 'must be a string') if ref $text;
  $text = trim($text);
  return _invalid('text',
    'must be at most ' . HACKBOT_FEEDBACK_MAX_TEXT . ' characters')
    if length($text) > HACKBOT_FEEDBACK_MAX_TEXT;
  return _invalid('text', 'is required without categories')
    if $text eq '' && !@$chosen;

  # In the order they are offered.
  my %chosen = map  { $_ => 1 } @$chosen;
  my @labels = map  { $_->{label} } grep { $chosen{$_->{id}} } @known;
  my @parts  = grep { $_ ne '' }
    (@labels ? 'What went wrong: ' . join(', ', @labels) : ''), $text;

  my $comment_text = join "\n\n", @parts;
  return ({text => $comment_text});
}

sub _invalid {
  my ($name, $err) = @_;
  return (undef, 'invalid_parameter', {name => $name, err => $err});
}

# Whether $limit is a usable [count, seconds] rate: exactly two positive
# integers. should_rate_limit takes a third value as its number of tries, and
# zero tries would let everything through.
sub _is_rate_limit {
  my ($limit) = @_;
  return 0 if ref $limit ne 'ARRAY' || @$limit != 2;
  foreach my $value (@$limit) {
    return 0 if !defined $value || ref $value || $value !~ /\A\d+\z/a;
    return 0 if $value < 1;
  }
  return 1;
}

# Whether $user has sent more feedback than the rate allows. Counts this
# request, and fails open when memcached is unreachable.
sub rate_limited {
  my ($class, $user) = @_;
  my $rules = eval {
    JSON::MaybeXS->new->decode(Bugzilla->params->{rate_limit_rules} // '{}');
  };
  my $limit = ref $rules eq 'HASH' ? $rules->{hackbot_feedback} : undef;
  $limit = HACKBOT_FEEDBACK_RATE_LIMIT if !_is_rate_limit($limit);
  return Bugzilla->memcached->should_rate_limit(
    'hackbot_feedback:' . $user->id, @$limit);
}

# Sends feedback of $type (rating or comment) from $user on $comment to Hackbot,
# with $content as returned by validate_$type. Returns {ok => 1}, or {ok => 0}
# with the failure logged.
sub submit {
  my ($class, $comment, $user, $type, $content) = @_;

  my $metadata = $comment->hackbot;
  my $client   = Bugzilla::Extension::Hackbot::Client->new;

  my $result = $client->submit_feedback(
    $type,
    {
      run_id => $metadata->{run},

      # Hackbot's action IDs are integers. With anything else, the feedback is
      # on the run as a whole.
      action_id => $metadata->{action} =~ /\A\d+\z/a
      ? $metadata->{action} + 0
      : undef,

      # Hackbot knows people by their stable ID. The nickname is public; name
      # and email are optional there and left out.
      identity =>
        {provider => 'bugzilla', id => '' . $user->id, nick => $user->nick},

      %$content,
    }
  );

  WARN("Hackbot: $type on comment "
      . $comment->id
      . ' was not sent: '
      . ($result->{errmsg} // 'unknown error'))
    unless $result->{ok};

  return $result;
}

1;
