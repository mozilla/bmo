# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Hackbot::API::V1::Feedback;

use 5.10.1;
use Mojo::Base qw( Mojolicious::Controller );

use Bugzilla::API::V1::Util qw(merge_request_params);
use Bugzilla::Comment;
use Bugzilla::Constants;
use Bugzilla::Extension::Hackbot::Feedback;

sub setup_routes {
  my ($class, $r) = @_;
  $r->post('/hackbot/comment_feedback/:comment_id/rating')
    ->to('Hackbot::API::V1::Feedback#submit_rating');
  $r->post('/hackbot/comment_feedback/:comment_id/comment')
    ->to('Hackbot::API::V1::Feedback#submit_comment');
}

# POST /rest/hackbot/comment_feedback/<comment_id>/rating
# Body: {rating: "helpful" | "not_helpful"}
# A new rating replaces the user's old one.
sub submit_rating {
  my ($self) = @_;
  return $self->_submit('rating');
}

# POST /rest/hackbot/comment_feedback/<comment_id>/comment
# Body: {text: "...", categories: [...]}, at least one of them
# Every comment is kept.
sub submit_comment {
  my ($self) = @_;
  return $self->_submit('comment');
}

sub _submit {
  my ($self, $type) = @_;
  Bugzilla->usage_mode(USAGE_MODE_MOJO_REST);

  my $user = $self->bugzilla->login(LOGIN_REQUIRED);
  $user->id || return $self->user_error('login_required');

  my $comment_id = $self->param('comment_id');
  return $self->user_error('invalid_parameter',
    {name => 'comment_id', err => 'must be a comment id'})
    unless $comment_id && $comment_id =~ /^\d+$/;

  my $comment = Bugzilla::Comment->new($comment_id)
    || return $self->user_error('invalid_parameter',
    {name => 'comment_id', err => 'no such comment'});

  # Throws unless the user can see the bug. Feedback on a comment someone
  # can't read is refused the same way.
  $comment->bug->check_is_visible();
  return $self->user_error('comment_is_private', {id => $comment->id})
    if $comment->is_private && !$user->is_insider;

  my $feedback_class = 'Bugzilla::Extension::Hackbot::Feedback';

  if (my $error = $feedback_class->cannot_rate($comment, $user)) {
    return $self->user_error($error);
  }

  my ($params, $error, $vars) = merge_request_params($self, ['categories']);
  return $self->user_error($error, $vars) if $error;

  my $validate = "validate_$type";
  my ($content, $invalid, $invalid_vars)
    = $feedback_class->$validate($comment, $params);
  return $self->user_error($invalid, $invalid_vars) if $invalid;

  # Every submission is a call to Hackbot, so it is throttled per user.
  return $self->user_error('rate_limit')
    if $feedback_class->rate_limited($user);

  # The error is logged server-side; the page only needs to know what failed.
  # The page calls a comment "details", as it isn't posted on the bug.
  my $name = $type eq 'rating' ? 'rating' : 'details';
  return $self->render(
    status => 502,
    json   => {
      error   => 1,
      message => "Your $name could not be sent to Hackbot. Try again later."
    }
  ) unless $feedback_class->submit($comment, $user, $type, $content)->{ok};

  return $self->render(json => $content);
}

1;
