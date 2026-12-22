# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::API::V1::Github;
use 5.10.1;
use Mojo::Base qw( Mojolicious::Controller );

use Bugzilla::Attachment;
use Bugzilla::Bug;
use Bugzilla::BugMail;
use Bugzilla::Constants;
use Bugzilla::Group;
use Bugzilla::Logging;
use Bugzilla::Milestone;
use Bugzilla::User;
use Bugzilla::User::APIKey;
use Bugzilla::Util qw(clean_text fetch_product_versions remote_ip);

use Bugzilla::Extension::TrackingFlags::Flag;
use Bugzilla::Extension::TrackingFlags::Flag::Bug;

use Digest::SHA qw(hmac_sha256_hex sha256_hex);
use JSON::Validator::Joi qw(joi);
use Mojo::Util  qw(secure_compare);
use Try::Tiny;

use constant BUG_RE => qr/\b[Bb]ug(?:[ -]|: )(\d+)\b/;

# Commit titles that undo earlier work. A push with any of these for a bug
# must not close it. Anchored to the start of the title so a normal
# commit that merely mentions the word "revert" still closes the bug.
use constant REVERT_RE => qr/^(?:Revert\b|Backed out (?:\d+ )?changesets?\b)/i;

sub setup_routes {
  my ($class, $r) = @_;
  $r->post('/github/pull_request')->to('V1::Github#pull_request');
  $r->post('/github/push_comment')->to('V1::Github#push_comment');
}

sub pull_request {
  my ($self) = @_;
  my $template = Bugzilla->template;
  Bugzilla->usage_mode(USAGE_MODE_MOJO_REST);

  # Return early if linking is not allowed
  return $self->code_error('github_pr_linking_disabled')
    if !Bugzilla->params->{github_pr_linking_enabled};

  # Return early if not a pull_request or ping event
  my $event = $self->req->headers->header('X-GitHub-Event');
  if (!$event || ($event ne 'pull_request' && $event ne 'ping')) {
    return $self->code_error('github_pr_not_pull_request');
  }

  # Verify that signature is correct based on shared secret
  my $webhook_auth = $self->_verify_signature;
  if (!$webhook_auth) {
    return $self->code_error('github_mismatch_signatures');
  }

  # If event is a ping and we passed the signature check
  # then return success
  if ($event eq 'ping') {
    return $self->render(json => {error => 0});
  }

  # Validate JSON input
  my $payload = $self->req->json;
  my @errors  = joi->object->props(
    action       => joi->string->required,
    pull_request => joi->required->object->props({
      html_url => joi->string->required,
      title    => joi->string->required,
      number   => joi->integer->required,

      # Optional: GitHub always sends it, but older callers and our own
      # tests post trimmed payloads and must keep working. Null is allowed
      # because GitHub's schema permits it for an author it cannot name.
      user => joi->props({login => joi->type(['string', 'null'])})
        ->type(['object', 'null']),
    }),
    repository =>
      joi->required->object->props({full_name => joi->string->required,})
  )->validate($payload);
  return $self->user_error('api_input_schema_error', {errors => \@errors})
    if @errors;

  # We are only interested in new pull request events
  # and not changes to existing ones (non-fatal).
  my $message;
  if ($payload->{action} ne 'opened') {
    $template->process('global/code-error.html.tmpl',
      {error => 'github_pr_invalid_event'}, \$message)
      || die $template->error();
    return $self->render(json => {error => 1, message => $message});
  }

  my $html_url   = $payload->{pull_request}->{html_url};
  my $title      = $payload->{pull_request}->{title};
  my $pr_number  = $payload->{pull_request}->{number};
  my $repository = $payload->{repository}->{full_name};
  (my $repo_filename = $repository) =~ s|/|_|g;

  # Find bug ID in the title and see if bug exists and client
  # can see it (non-fatal).
  my ($bug_id) = $title =~ BUG_RE;
  my $bug = Bugzilla::Bug->new($bug_id);
  if ($bug->{error} || !Bugzilla->user->can_see_bug($bug->id)) {
    $template->process('global/code-error.html.tmpl',
      {error => 'github_pr_bug_not_found'}, \$message)
      || die $template->error();
    return $self->render(json => {error => 1, message => $message});
  }

  # Check if bug already has this pull request attached (non-fatal)
  foreach my $attachment (@{$bug->attachments}) {
    next if $attachment->contenttype ne 'text/x-github-pull-request';
    if ($attachment->data eq $html_url) {
      $template->process('global/code-error.html.tmpl',
        {error => 'github_pr_attachment_exists'}, \$message)
        || die $template->error();
      return $self->render(json => {error => 1, message => $message});
    }
  }

  # Record which webhook credential authenticated this privileged request so
  # that abuse of a leaked bot key remains attributable after the fact.
  INFO(sprintf(
    'github pull_request webhook authenticated as %s (%s) from %s: bug %s, repo %s',
    $webhook_auth->{login}, $webhook_auth->{via}, remote_ip(),
    $bug->id, clean_text($repository)
  ));

  # The identity whose bug visibility scopes this request (see _verify_signature).
  my $webhook_user = $webhook_auth->{user};

  # Create new attachment using pull request URL as attachment content.
  # /rest has no login middleware, so there is no authenticated user to write
  # as; we adopt the shared github-automation account. The bug was already
  # gated above against the caller -- anonymous here -- so this only ever runs
  # for public bugs. Only the groups (not bless_groups) are elevated because
  # the webhook never manages group memberships: it only files attachments,
  # comments, and flags.
  my $auto_user = Bugzilla::User->check({name => 'github-automation@bmo.tld'});
  $auto_user->{groups} = [Bugzilla::Group->get_all];
  Bugzilla->set_user($auto_user);

  my $timestamp = Bugzilla->dbh->selectrow_array("SELECT NOW()");

  my $attachment = Bugzilla::Attachment->create({
    bug         => $bug,
    creation_ts => $timestamp,
    data        => $html_url,
    description => "[$repository] $title (#$pr_number)",
    filename    => "github-$repo_filename-$pr_number-url.txt",
    ispatch     => 0,
    isprivate   => 0,
    mimetype    => 'text/x-github-pull-request',
  });

  # Insert a comment about the new attachment into the database. Attribute it to
  # the webhook credential that triggered the action so the identity behind the
  # github-automation change is visible in bug history, not just server logs.
  $bug->add_comment(
    "(via GitHub webhook, authenticated as $webhook_auth->{login})",
    {
      type        => CMT_ATTACHMENT_CREATED,
      extra_data  => $attachment->id,
      is_markdown => (Bugzilla->params->{use_markdown} ? 1 : 0)
    }
  );

  # Assign the bug to whoever opened the pull request. We deliberately use the
  # author from the payload rather than the account that called this endpoint:
  # the webhook is delivered by a shared bot account, so the caller tells us
  # nothing about who actually wrote the code.
  #
  # The transaction holds the row lock _auto_assign_bug takes until update()
  # has written the assignment.
  Bugzilla->dbh->bz_start_transaction;

  my $assigned
    = $self->_auto_assign_bug($bug, $payload->{pull_request}->{user}->{login});

  my $changes = $bug->update($timestamp);

  Bugzilla->dbh->bz_commit_transaction;

  # Fixup attachments with same github pull request but on different bugs
  my %other_bugs;
  my $other_attachments = Bugzilla::Attachment->match({
    mimetype => 'text/x-github-pull-request',
    filename => "github-$repo_filename-$pr_number-url.txt",
    WHERE    => {'bug_id != ? AND NOT isobsolete' => $bug->id}
  });
  foreach my $attachment (@$other_attachments) {

    # data doesn't match this URL, skip it
    next if $attachment->data ne $html_url;

    # Bugzilla->user is the all-groups automation user at this point, so it can
    # see every bug. Check visibility as the original caller instead, otherwise
    # we would obsolete attachments and comment on bugs the caller cannot see.
    if (!$webhook_user->can_see_bug($attachment->bug_id)) {
      WARN( 'github pull_request: not obsoleting attachment '
          . $attachment->id
          . ' on bug '
          . $attachment->bug_id
          . ': caller cannot see that bug');
      next;
    }

    $other_bugs{$attachment->bug_id}++;
    my $moved_comment
      = "GitHub pull request attachment was moved to bug "
      . $bug->id
      . ". Setting attachment "
      . $attachment->id
      . " to obsolete.\n"
      . "(via GitHub webhook, authenticated as $webhook_auth->{login})";
    $attachment->set_is_obsolete(1);
    $attachment->bug->add_comment(
      $moved_comment,
      {
        type        => CMT_ATTACHMENT_UPDATED,
        extra_data  => $attachment->id,
        is_markdown => (Bugzilla->params->{use_markdown} ? 1 : 0)
      }
    );
    $attachment->bug->update($timestamp);
    $attachment->update($timestamp);
  }

  # Attaching the pull request URL has always been silent, but handing a bug
  # to a new owner and changing its status without telling anyone is not.
  $self->_send_assignment_mail($bug, $changes) if $assigned;

  # Return new attachment id when successful
  return $self->render(json => {error => 0, id => $attachment->id});
}

sub push_comment {
  my ($self) = @_;
  my $template = Bugzilla->template;
  Bugzilla->usage_mode(USAGE_MODE_MOJO_REST);

  # Return early if push commenting is not allowed
  return $self->code_error('github_push_comment_disabled')
    if !Bugzilla->params->{github_push_comment_enabled};

  # Return early if not a push or ping event
  my $event = $self->req->headers->header('X-GitHub-Event');
  if (!$event || ($event ne 'push' && $event ne 'ping')) {
    return $self->code_error('github_push_comment_not_push');
  }

  # Verify that signature is correct based on shared secret
  my $webhook_auth = $self->_verify_signature;
  if (!$webhook_auth) {
    return $self->code_error('github_mismatch_signatures');
  }

  # If event is a ping and we passed the signature check
  # then return success
  if ($event eq 'ping') {
    return $self->render(json => {error => 0});
  }

  # Validate JSON input
  my $payload = $self->req->json;
  my @errors  = joi->object->props(
    ref => joi->string->required,
    repository => joi->required->object->props({
      full_name      => joi->string->required,
      default_branch => joi->string->required,
    }),
    commits => joi->array->items(joi->object->props({
      message => joi->string->required,
      url     => joi->string->required,
      author  => joi->required->object->props({
        name     => joi->string->required,
        username => joi->string,
      }),
    })),
  )->validate($payload);
  return $self->user_error('api_input_schema_error', {errors => \@errors})
    if @errors;

  my $ref            = $payload->{ref};
  my $repository     = $payload->{repository}->{full_name};
  my $default_branch = $payload->{repository}->{default_branch};
  my $commits        = $payload->{commits};
  my ($branch)       = $ref =~ /refs\/heads\/(.*)$/;

  # Return success early if there are no commits
  # or the branch is not one we are interested in.
  if (!@{$commits} || $branch !~ /^(?:$default_branch|releases_v\d+)$/) {
    return $self->render(json => {error => 0});
  }

  # Keep a list of bug ids that need to have comments added.
  # We also use this for sending email later.
  # Use a hash so we don't have duplicates. If multiple commits
  # reference the same bug ID, then only one comment will be added
  # with the text combined.
  # When the comment is created, we will store the comment id to
  # return to the caller.
  my %update_bugs;

  # Create a separate comment for each commit
  foreach my $commit (@{$commits}) {
    my $message = $commit->{message};
    my $url     = $commit->{url};

    # author.username is not always available but author.name should be.
    # We will format the author portion of the comment differently
    # depending on which values we get.
    my $author;
    if ($commit->{author}->{username}) {
      $author = 'https://github.com/' . $commit->{author}->{username};
    }
    else {
      $author = $commit->{author}->{name};
    }

    if (!$url || !$message) {
      return $self->code_error('github_pr_invalid_json');
    }

    # Find bug ID in the title and see if bug exists
    my ($bug_id) = $message =~ BUG_RE;
    next if !$bug_id;

    # Only include the first line of the commit message
    $message = (split /\n/, $message)[0];

    my $comment_text = "Authored by $author\n$url\n[$branch] $message";

    $update_bugs{$bug_id} ||= [];
    push @{$update_bugs{$bug_id}},
      {text => $comment_text, is_revert => $message =~ REVERT_RE ? 1 : 0};
  }

  # Restrict this request to the bugs the authenticated webhook credential can
  # actually see. The bug ids above come from commit messages, which anyone able
  # to land on a monitored branch controls, and the write loop below runs as
  # github-automation@bmo.tld with every group -- so without this gate a commit
  # message naming a confidential bug id would comment on and resolve that bug.
  # The scoping identity is resolved by _verify_signature.
  my $webhook_user = $webhook_auth->{user};

  my %visible_bugs
    = map { $_ => 1 } @{$webhook_user->visible_bugs([keys %update_bugs])};
  my @denied_bugs = grep { !$visible_bugs{$_} } keys %update_bugs;
  if (@denied_bugs) {
    delete @update_bugs{@denied_bugs};
    WARN(sprintf(
      'github push_comment webhook authenticated as %s (%s) from %s: '
        . 'ignoring bug(s) %s not visible to that account, repo %s',
      $webhook_auth->{login}, $webhook_auth->{via},
      remote_ip(),            join(',', sort { $a <=> $b } @denied_bugs),
      clean_text($repository)
    ));
  }

  # If no bugs were found, then we return an error. Bugs dropped by the
  # visibility gate above land here too, so a bug the credential cannot see is
  # indistinguishable from one that does not exist -- the response cannot be
  # used as an oracle for confidential bug ids.
  if (!keys %update_bugs) {
    return $self->code_error('github_push_comment_bug_not_found');
  }

  # Record which webhook credential authenticated this privileged request so
  # that abuse of a leaked bot key remains attributable after the fact.
  INFO(sprintf(
    'github push_comment webhook authenticated as %s (%s) from %s: bugs %s, repo %s',
    $webhook_auth->{login}, $webhook_auth->{via},
    remote_ip(),            join(',', sort { $a <=> $b } keys %update_bugs),
    clean_text($repository)
  ));

  # /rest has no login middleware, so there is no authenticated user to write
  # as; we adopt the shared github-automation account. %update_bugs was already
  # narrowed to bugs the signing bot can see, so this elevation only spares the
  # bot from needing edit rights -- it does not widen which bugs are reachable.
  # Only the groups (not bless_groups) are elevated because the webhook never
  # manages group memberships: it only adds comments and sets flags.
  my $auto_user = Bugzilla::User->check({name => 'github-automation@bmo.tld'});
  $auto_user->{groups} = [Bugzilla::Group->get_all];
  Bugzilla->set_user($auto_user);

  # Update every bug in one transaction so a failure on any of them rolls back
  # the whole push; a GitHub redelivery then cannot duplicate comments on bugs
  # that were already updated. Bugmail is sent only after the commit.
  my $dbh = Bugzilla->dbh;
  my @updated_bug_ids;
  $dbh->bz_start_transaction;

  # Actually create the comments in this loop. Sorted so concurrent pushes
  # lock bugs in the same order and cannot deadlock each other.
  foreach my $bug_id (sort { $a <=> $b } keys %update_bugs) {
    my $bug = Bugzilla::Bug->new({id => $bug_id, cache => 1});
    # Skip bug silently if it does not exist
    next if $bug->{error};

    # Create a single comment if one or more commits reference the same bug
    my $comment_text;
    foreach my $comment (@{$update_bugs{$bug_id}}) {
      $comment_text .= $comment->{text} . "\n\n";
    }

    # Close the bug as RESOLVED/FIXED unless it has the 'leave-open' keyword
    # or is already closed. If any commit for this bug is a revert/backout,
    # leave it open and say why, since it would otherwise have been closed.
    # A push can carry a fix and a revert of that fix together, so one revert
    # is enough to make "fixed" unsafe to assume.
    my $close_bug
      = !$bug->has_keyword('leave-open')
      && $bug->status ne 'RESOLVED'
      && $bug->status ne 'VERIFIED';
    if ($close_bug && grep { $_->{is_revert} } @{$update_bugs{$bug_id}}) {
      $close_bug = 0;
      $comment_text .= "Bug left open because one or more of the pushed commits "
        . "is a revert or backout.\n\n";
    }

    # Attribute the automated comment to the webhook credential that triggered
    # it, so the bot behind a github-automation action is visible in bug history
    # (not just server logs) and any leaked-key abuse is traceable on the bug.
    $comment_text .= "(via GitHub webhook, authenticated as $webhook_auth->{login})";

    # Set all parameters
    my $set_all = {
      comment => {
        body => $comment_text
      }
    };

    if ($close_bug) {
      # Set the bugs status to RESOLVED/FIXED
      $set_all->{bug_status} = 'RESOLVED';
      $set_all->{resolution} = 'FIXED';

      # Update the qe-verify flag if not set and the bug was closed.
      # Do not set the flag if the no-qe-verify parameter is true.
      if (!$self->param('no-qe-verify')) {
        my $found_flag;
        foreach my $flag (@{$bug->flags}) {

          # Ignore for all flags except `qe-verify`.
          next if $flag->name ne 'qe-verify';
          $found_flag = 1;
          last;
        }

        if (!$found_flag) {
          my $qe_flag = Bugzilla::FlagType->new({name => 'qe-verify'});
          if ($qe_flag) {
            $bug->set_flags(
              [],
              [{
                flagtype => $qe_flag,
                setter   => Bugzilla->user,
                status   => '+',
                type_id  => $qe_flag->id,
              }]
            );
          }
        }
      }

      # Currently tailored for mozilla-mobile/firefox-android only
      if ($repository eq 'mozilla-mobile/firefox-android') {

        # Update the milestone to the nightly branch if default branch
        if ($ref =~ /refs\/heads\/$default_branch/) {
          $self->_set_nightly_milestone($bug, $set_all);
        }

        # Update the status flag to 'fixed' if one exists for the current branch
        $self->_set_status_flag($bug, $set_all, $branch);
      }
    }

    $bug->set_all($set_all);
    $bug->update();

    my $comments       = $bug->comments({order => 'newest_to_oldest'});
    my $new_comment_id = $comments->[0]->id;

    $update_bugs{$bug_id} = {id => $new_comment_id, text => $comment_text};
    push @updated_bug_ids, $bug_id;
  }

  $dbh->bz_commit_transaction;

  # Send mail
  foreach my $bug_id (@updated_bug_ids) {
    Bugzilla::BugMail::Send($bug_id, {changer => Bugzilla->user});
  }

  # Return comment id when successful
  return $self->render(json => {error => 0, bugs => \%update_bugs});
}

# Assign $bug to the Bugzilla account linked to $github_username, if we know
# of one, and move it out of an unowned status. Returns true if the bug was
# assigned. Nothing here is fatal: the pull request has already been attached
# by the time we are called, and failing the request would make GitHub
# redeliver the webhook and attach it a second time.
sub _auto_assign_bug {
  my ($self, $bug, $github_username) = @_;

  return 0 if !Bugzilla->params->{github_pr_auto_assign_enabled};
  return 0 if !defined $github_username || $github_username eq '';

  my $assigned = 0;

  # Under ERROR_MODE_MOJO, Throw*Error stashes the error on the controller and
  # dies with no message. That would leave a caught error behind for the reply
  # to report later, and give our warnings nothing to say, so have errors die
  # with their message instead until we are done. Both try blocks below fall
  # through to the one place that puts the old mode back, so do not return
  # from this sub before then.
  my $old_error_mode = Bugzilla->error_mode;
  Bugzilla->error_mode(ERROR_MODE_DIE);

  try {
    # is_unassigned and the mapping table both come from the BMO extension
    # rather than from core, so load them inside the try: if that extension
    # is ever disabled we must not die here and leave the attachment behind
    # with no comment or activity.
    require Bugzilla::Extension::BMO::GitHubUserMap;

    # Never take a bug away from whoever already owns it.
    return if !$bug->is_unassigned;

    my $assignee
      = Bugzilla::Extension::BMO::GitHubUserMap->get_user($github_username);
    return if !$assignee;

    # Being a bug's assignee grants read access to it whatever its groups say
    # (see Bugzilla::User::visible_bugs), so assigning an account that cannot
    # already see the bug would disclose it. We are running as the all-groups
    # automation user, which is why this has to be asked of the prospective
    # assignee and not of Bugzilla->user.
    if (!$assignee->can_see_bug($bug->id)) {
      WARN('Not auto-assigning bug '
          . $bug->id
          . ' to '
          . $assignee->login
          . " ($github_username): that account cannot see the bug.");
      return;
    }

    # $bug was loaded before the attachment was created, so someone may have
    # taken it since, and update() would overwrite them. Check the stored
    # owner under a row lock that the caller's transaction holds. A locking
    # read rather than a conditional UPDATE, because update() reads the old
    # values back to decide what changed and would then log nothing.
    my $owner_id
      = Bugzilla->dbh->selectrow_array(
      'SELECT assigned_to FROM bugs WHERE bug_id = ? FOR UPDATE',
      undef, $bug->id);
    if ($owner_id != $bug->assigned_to->id) {
      WARN('Not auto-assigning bug '
          . $bug->id
          . " to $github_username: its assignee changed during the request.");
      return;
    }

    $bug->set_assigned_to($assignee);
    $assigned = 1;
  }
  catch {
    WARN("Unable to auto-assign bug " . $bug->id . " to $github_username: $_");
  };

  # A bug with a real assignee should not be left sitting in an unowned
  # status. Installations that predate the CONFIRMED/IN_PROGRESS rename
  # (bugzilla.mozilla.org among them) still call those statuses NEW and
  # ASSIGNED, so go by whichever names the workflow actually offers rather
  # than assuming either set. This is attempted separately from the assignment
  # above so that a workflow which refuses the transition does not also cost
  # us the assignee, and so that the warning says what actually failed.
  try {
    return if !$assigned;
    return
      if !grep { $bug->bug_status eq $_ } qw(UNCONFIRMED NEW CONFIRMED REOPENED);

    # statuses_available rather than status->can_change_to, because that is
    # what set_bug_status validates against: it also applies the per-field
    # change permissions and drops UNCONFIRMED in products that disallow it.
    my %available = map { $_->name => 1 } @{$bug->statuses_available};
    foreach my $status (qw(ASSIGNED IN_PROGRESS)) {
      next if !$available{$status};
      $bug->set_bug_status($status);
      last;
    }
  }
  catch {
    WARN('Auto-assigned bug '
        . $bug->id
        . " to $github_username but could not update its status: $_");
  };

  Bugzilla->error_mode($old_error_mode);

  return $assigned;
}

# Notify the new assignee and everyone else on the bug. send_changes rather
# than BugMail::Send so that the previous owner and any blocked bugs hear too.
# Not fatal, and run with ERROR_MODE_DIE, for the reasons _auto_assign_bug
# gives: the bug has already been changed by the time we are called.
sub _send_assignment_mail {
  my ($self, $bug, $changes) = @_;

  my $old_error_mode = Bugzilla->error_mode;
  Bugzilla->error_mode(ERROR_MODE_DIE);

  try {
    $bug->send_changes($changes);
  }
  catch {
    WARN('Auto-assigned bug ' . $bug->id . " but could not send bugmail: $_");
  };

  Bugzilla->error_mode($old_error_mode);
}

# Verify the request signature and identify which webhook credential signed it.
# Returns a hashref describing the authenticated credential on success, or undef
# on failure:
#   user  - the Bugzilla::User whose bug visibility scopes this request
#   login - identity string for logs and bug comments
#   via   - which credential matched, for logs
# Callers still perform the privileged bug mutations as the shared
# github-automation account, but must gate bug access on {user} and log the
# identity so that abuse of a leaked bot key remains attributable after the fact.
#
# This must be called *before* set_user($auto_user): the legacy-secret path
# captures Bugzilla->user, which afterwards is the all-groups automation account.
sub _verify_signature {
  my ($self)             = @_;
  my $payload            = $self->req->body;
  my $received_signature = $self->req->headers->header('X-Hub-Signature-256');

  return undef if !$received_signature;

  # Fast path: check legacy shared secret first during migration period.
  # Operators should migrate to per-bot API keys and clear this parameter.
  # The legacy secret carries no bot identity, so it is scoped to the
  # (unauthenticated) request user and is limited to public bugs.
  my $legacy_secret = Bugzilla->params->{github_pr_signature_secret};
  if ($legacy_secret) {
    my $expected = 'sha256=' . hmac_sha256_hex($payload, $legacy_secret);
    return {
      user  => Bugzilla->user,
      login => 'shared-secret',
      via   => 'legacy shared secret',
      }
      if secure_compare($expected, $received_signature);
  }

  # Fetch all non-revoked, non-sticky API keys for enabled users in the
  # github-webhook-bot group. Each webhook key has its own webhook secret,
  # which the bot account uses as the GitHub webhook secret, so individual keys
  # can be revoked without affecting other integrations. Sticky keys are excluded
  # because they are IP-bound and not appropriate for webhook use from GitHub's
  # IP ranges.
  # Disabled accounts are excluded to match Bugzilla::Auth, which rejects a
  # disabled user after credential verification; without this, disabling a
  # compromised bot would leave its webhook keys working.
  my $dbh  = Bugzilla->dbh;
  my $keys = $dbh->selectall_arrayref(
    "SELECT uak.id, uak.webhook, uak.api_key, uak.api_key_hash, uak.user_id,
            p.login_name
       FROM user_api_keys uak
       INNER JOIN user_group_map ugm ON ugm.user_id = uak.user_id
       INNER JOIN profiles p ON p.userid = uak.user_id
       INNER JOIN " . $dbh->quote_identifier('groups') . " g ON g.id = ugm.group_id
      WHERE g.name = 'github-webhook-bot'
        AND p.is_enabled = 1
        AND uak.revoked = 0
        AND uak.sticky = 0
        AND ugm.isbless = 0
        AND ugm.grant_type = " . GRANT_DIRECT, {Slice => {}}
  );

  # A webhook key signs with its webhook secret, never with its api_key column.
  # ponytail: another key signs with its api_key column, so that webhooks set up
  # before bug 2092676 keep working until that column is dropped. Operators
  # find the keys that still sign so by their last_webhook_used.
  # Without webhook_key_secret, webhook keys cannot sign, but the others still
  # do.
  my $webhook_keys = Bugzilla->localconfig->webhook_key_secret;
  foreach my $key_row (@{$keys}) {
    my $webhook = $key_row->{webhook};
    next if $webhook && !$webhook_keys;

    # A key created since bug 2092676 holds a random value in its api_key
    # column, not its key, which would otherwise sign: only a key whose text is
    # stored there, from before, signs with it.
    next
      if !$webhook
      && defined $key_row->{api_key_hash}
      && sha256_hex($key_row->{api_key}) ne $key_row->{api_key_hash};
    my $secret
      = $webhook
      ? Bugzilla::User::APIKey->derive_webhook_secret($key_row->{id})
      : $key_row->{api_key};
    my $expected = 'sha256=' . hmac_sha256_hex($payload, $secret);
    if (secure_compare($expected, $received_signature)) {
      # Track key usage so operators can see which key last authenticated a webhook request
      $dbh->do(
        "UPDATE user_api_keys SET last_used = LOCALTIMESTAMP(0),
                last_webhook_used = LOCALTIMESTAMP(0), last_used_ip = ?
          WHERE id = ?", undef, remote_ip(), $key_row->{id}
      );
      return {
        user  => Bugzilla::User->new({id => $key_row->{user_id}, cache => 1}),
        login => $key_row->{login_name},
        via   => "api key id $key_row->{id}, "
          . ($webhook ? 'webhook secret' : 'api_key'),
      };
    }
  }

  return undef;
}

# If the ref matches a certain branch pattern for the repo we are interested
# in, then we also need to set the appropriate status flag to 'fixed'.
sub _set_status_flag {
  my ($self, $bug, $set_all, $branch) = @_;

  # In order to determine the appropriate status flag for the default
  # branch, we have to find out what the current *nightly* Firefox version is.
  # fetch_product_versions() calls an API endpoint maintained by rel-eng that
  # returns all of the current product versions so we can use that.
  my $version;
  if ($branch eq 'main' || $branch eq 'master') {
    my $versions = fetch_product_versions('firefox');
    return if (!$versions || !exists $versions->{FIREFOX_NIGHTLY});
    ($version) = split /[.]/, $versions->{FIREFOX_NIGHTLY};
  }
  # Release branches already have the version number embedded in the name.
  else {
    ($version) = $branch =~ /^releases_v(\d+)$/;
  }
  return if !$version;

  # Load the appropriate status flag.
  my $status_field = 'cf_status_firefox' . $version;
  my $flag = Bugzilla::Extension::TrackingFlags::Flag->new({name => $status_field});

  # Return if the flag doesn't exist for some reason or the value fixed is already set
  return if (!$flag || $bug->$status_field eq 'fixed');

  $set_all->{$status_field} = 'fixed';
}

# If the bug is being closed, then we also need to set the appropriate
# nightly milestone version.
sub _set_nightly_milestone {
  my ($self, $bug, $set_all) = @_;

  # In order to determine the appropriate status flag for the 'master/main'
  # branch, we have to find out what the current *nightly* Firefox version is.
  # fetch_product_versions() calls an API endpoint maintained by rel-eng that
  # returns all of the current product versions so we can use that.
  my $versions = fetch_product_versions('firefox');
  return if (!$versions || !exists $versions->{FIREFOX_NIGHTLY});
  my ($version) = split /[.]/, $versions->{FIREFOX_NIGHTLY};
  return if !$version;

  # Load the appropriate milestone.
  my $value = "$version Branch";
  my $milestone
    = Bugzilla::Milestone->new({product => $bug->product_obj, name => $value});
  return if !$milestone;

  # Update the milestone
  $set_all->{target_milestone} = $milestone->name;
}

1;
