#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2086122: readers rate Hackbot comments, and Bugzilla forwards the
# feedback to Hackbot without storing it. Requests go through the real REST
# API, in-process with Test::Mojo; the Hackbot client is replaced so that what
# would be sent can be checked.

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla;
BEGIN { Bugzilla->extensions }
use Bugzilla::App ();
use Bugzilla::Comment;
use Bugzilla::Config qw(SetParam write_params);
use Bugzilla::Extension::Hackbot::Client;
use Bugzilla::Extension::Hackbot::Config;
use Bugzilla::Extension::Hackbot::Feedback;
use Bugzilla::Group;
use Bugzilla::Test::Util qw(create_user issue_api_key);
use Bugzilla::User;

use JSON ();
use Test::More;
use Test::Mojo;

# What would have been sent to Hackbot, and what Hackbot answers.
my @sent;
my $hackbot_result = {ok => 1};
{
  no warnings 'redefine';
  *Bugzilla::Extension::Hackbot::Client::submit_feedback = sub {
    my ($self, $feedback) = @_;
    push @sent, $feedback;
    return $hackbot_result;
  };
}

# The app reads params from the database (through memcached) on every
# request, so set them there, and put them back afterwards.
my %original_params = map { $_ => Bugzilla->params->{$_} // '' }
  qw(hackbot_user hackbot_feedback_enabled hackbot_feedback_categories);

sub set_params {
  my (%params) = @_;
  SetParam($_, $params{$_}) foreach keys %params;
  write_params();
  delete Bugzilla->request_cache->{$_}
    foreach qw(hackbot_user_ids hackbot_feedback_categories);
}

END { set_params(%original_params) if %original_params }

my $admin = Bugzilla::User->check({id => 1});
Bugzilla->set_user($admin);

# Reused on a rerun.
my $hackbot = create_user('hackbot@hackbot-feedback.test', '*');
my $reader  = create_user('reader@hackbot-feedback.test',  '*');
my $other   = create_user('other@hackbot-feedback.test',   '*');

# The rate limit is counted in memcached for a minute, so a rerun gets a new
# user rather than the last run's count.
my $limited = create_user("limited-$$\@hackbot-feedback.test", '*');

my %api_key = map { $_->login => issue_api_key($_->login)->api_key } $admin,
  $hackbot, $reader, $other, $limited;

set_params(
  hackbot_user                => $hackbot->login,
  hackbot_feedback_enabled    => 1,
  hackbot_feedback_categories =>
    Bugzilla::Extension::Hackbot::Config::DEFAULT_FEEDBACK_CATEGORIES,
);

# One Test::Mojo for the whole file: building the app twice makes CGI::Compile
# die with "Tried to load admin.cgi more than once".
my $t = Test::Mojo->new('Bugzilla::App');

sub api_headers {
  my ($user) = @_;
  return {'X-Bugzilla-API-Key' => $api_key{$user->login}};
}

sub file_bug {
  $t->post_ok(
    '/rest/bug' => api_headers($admin) => json => {
      product     => 'Firefox',
      component   => 'General',
      version     => 'Trunk',
      type        => 'defect',
      severity    => 'normal',
      op_sys      => 'Unspecified',
      platform    => 'Unspecified',
      summary     => 'Hackbot comment feedback',
      description => 'A bug for Hackbot to comment on',
    }
  )->status_is(200, 'the bug is filed')
    or diag $t->tx->res->body;
  return $t->tx->res->json->{id};
}

sub post_comment {
  my ($bug_id, $user, $text) = @_;
  $t->post_ok("/rest/bug/$bug_id/comment" => api_headers($user) => json =>
      {comment => $text, is_markdown => 1})->status_is(201, 'the comment is added')
    or diag $t->tx->res->body;
  return Bugzilla::Comment->new($t->tx->res->json->{id});
}

sub block {
  my ($agent) = @_;
  return join("\n",
    '---', 'hackbot:', '  run: abc-123', '  action: f00', "  agent: $agent",
    '---', '', 'The failure is here.');
}

sub rate {
  my ($comment, $user, $body) = @_;
  return $t->post_ok('/rest/hackbot/comment_feedback/' . $comment->id =>
      ($user ? api_headers($user) : {}) => json => $body);
}

my $bug_id  = file_bug();
my $triage  = post_comment($bug_id, $hackbot, block('frontend-triage'));
my $bug_fix = post_comment($bug_id, $hackbot, block('bug-fix'));
my $spoof   = post_comment($bug_id, $other,   block('frontend-triage'));
my $plain   = post_comment($bug_id, $hackbot, 'No metadata here.');

# Rating and sending.

@sent = ();
rate($triage, $reader, {rating => 'helpful'})->status_is(200)
  ->json_is('/rating', 'helpful')->json_is('/categories', [])
  ->json_is('/text', '');
is_deeply(
  \@sent,
  [{
    run_id           => 'abc-123',
    action_id        => 'f00',
    agent            => 'frontend-triage',
    bug_id           => $bug_id,
    comment_id       => $triage->id,
    user_id          => $reader->id,
    user_is_editbugs => JSON::false,
    rating           => 'helpful',
    categories       => [],
    text             => '',
  }],
  'a rating is sent to Hackbot with the run it belongs to'
);

@sent = ();
rate(
  $triage, $reader,
  {
    rating     => 'not_helpful',
    categories => ['wrong-cause', 'wrong-file'],
    text       => "  It edited the wrong file.  \n",
  }
)->status_is(200)->json_is('/categories', ['wrong-file', 'wrong-cause'])
  ->json_is('/text', 'It edited the wrong file.');
is(scalar @sent,          1,                         'one request per submit');
is($sent[0]->{rating},    'not_helpful',             'rating is sent');
is_deeply($sent[0]->{categories}, ['wrong-file', 'wrong-cause'],
  'categories are sent in the order they are offered');
is($sent[0]->{text}, 'It edited the wrong file.', 'text is trimmed');

rate($triage, $reader,
  {rating => 'helpful', categories => ['wrong-file'], text => 'Spot on.'})
  ->status_is(200)->json_is('/categories', [])->json_is('/text', 'Spot on.');

@sent = ();
rate($triage, $reader,
  {rating => undef, categories => ['wrong-file'], text => 'See bug 1.'})
  ->status_is(200)->json_is('/rating', undef)->json_is('/categories', [])
  ->json_is('/text', 'See bug 1.');
is($sent[0]->{text}, 'See bug 1.', 'text is sent without a rating');

rate($triage, $reader, {rating => undef})->status_is(200)
  ->json_is('/rating', undef)->json_is('/text', '');
is($sent[1]->{rating}, undef, 'taking a rating back is sent');

rate($triage, $admin, {rating => 'helpful'})->status_is(200);
is($sent[-1]->{user_is_editbugs}, JSON::true, 'an editbugs member is marked');

# Invalid requests send nothing.

@sent = ();
rate($triage, $reader, {rating => 'great'})->status_is(400)
  ->json_like('/message', qr/rating/);
rate($triage, $reader, {rating => 'not_helpful', categories => ['bogus']})
  ->status_is(400)->json_like('/message', qr/unknown category/);
rate($bug_fix, $reader,
  {rating => 'not_helpful', categories => ['wrong-file']})->status_is(400,
  'an agent with no categories takes none');
rate($triage, $reader, {rating => 'helpful', text => 'x' x 2001})
  ->status_is(400)->json_like('/message', qr/2000/);
rate($spoof, $reader, {rating => 'helpful'})->status_is(400)
  ->json_like('/message', qr/Only comments written by Hackbot/);
rate($plain, $reader, {rating => 'helpful'})
  ->status_is(400, 'a Hackbot comment without metadata takes no feedback');
rate($triage, undef, {rating => 'helpful'})->status_is(401);
is(scalar @sent, 0, 'nothing is sent for a refused request');

rate($bug_fix, $reader, {rating => 'not_helpful', text => 'Wrong tree.'})
  ->status_is(200, 'an agent with no categories still takes text');

# Feedback goes to Hackbot, so none is taken on a private comment or on a bug
# in a security group, even from people who can read them.

my $private = post_comment($bug_id, $hackbot, block('bug-fix'));
Bugzilla->dbh->do('UPDATE longdescs SET isprivate = 1 WHERE comment_id = ?',
  undef, $private->id);
@sent = ();
ok(!$reader->is_insider, 'the reader is not an insider');
rate($private, $reader, {rating => 'helpful'})->json_is('/error', 1)
  ->json_like('/message', qr/private/i);

SKIP: {
  skip 'the admin is not an insider', 3 unless $admin->is_insider;
  rate($private, $admin, {rating => 'helpful'})->json_is('/error', 1)
    ->json_like('/message', qr/only be given on public comments/);
}
is(scalar @sent, 0, 'nothing is sent for a private comment');

my $secure_bug     = file_bug();
my $secure_comment = post_comment($secure_bug, $hackbot, block('frontend-triage'));
my $admin_group    = Bugzilla::Group->check({name => 'admin'});
Bugzilla->dbh->do('INSERT INTO bug_group_map (bug_id, group_id) VALUES (?, ?)',
  undef, $secure_bug, $admin_group->id);
Bugzilla->memcached->clear({table => 'bugs', id => $secure_bug});

@sent = ();
rate($secure_comment, $admin, {rating => 'helpful'})->json_is('/error', 1)
  ->json_like('/message', qr/only be given on public comments/);
is(scalar @sent, 0, 'nothing is sent for a bug in a security group');

Bugzilla->set_user($admin);
is(Bugzilla::Comment->new($secure_comment->id)->hackbot_feedback,
  undef, 'no controls on a bug in a security group');
is(Bugzilla::Comment->new($private->id)->hackbot_feedback,
  undef, 'no controls on a private comment');

# Each submission calls Hackbot, so one user can only send so many. A
# hackbot_feedback entry in rate_limit_rules is used only if it is two
# positive whole numbers.

my $is_rate_limit = \&Bugzilla::Extension::Hackbot::Feedback::_is_rate_limit;
ok($is_rate_limit->([30, 60]),     'a rate of 30 a minute is used');
ok($is_rate_limit->(['30', '60']), 'numbers given as strings are used');
ok(!$is_rate_limit->([0,    60]),    'a zero count is not');
ok(!$is_rate_limit->(['30', '1m']),  'a value with a unit is not');
ok(!$is_rate_limit->([30]),          'a single value is not');
ok(!$is_rate_limit->([30, 60, 0]),   'a third value is not');
ok(!$is_rate_limit->([undef, 60]),   'a missing value is not');
ok(!$is_rate_limit->([[30], 60]),    'a nested list is not');
ok(!$is_rate_limit->({count => 30}), 'an object is not');
ok(!$is_rate_limit->(undef),         'no entry is not');

SKIP: {
  skip 'memcached is not available', 5 unless Bugzilla->memcached->{memcached};

  my ($count) = @{Bugzilla::Extension::Hackbot::Constants::HACKBOT_FEEDBACK_RATE_LIMIT()};
  my $allowed = grep { !Bugzilla::Extension::Hackbot::Feedback->rate_limited($limited) }
    1 .. $count;
  is($allowed, $count, "the first $count submissions are allowed");

  @sent = ();
  rate($triage, $limited, {rating => 'helpful'})->json_is('/error', 1)
    ->json_like('/message', qr/rate limit/i);
  is(scalar @sent, 0, 'nothing is sent past the limit');
}

# Hackbot is down.

$hackbot_result = {ok => 0, status => 503, errmsg => '503 Service Unavailable'};
rate($triage, $reader, {rating => 'helpful'})->status_is(502)
  ->json_like('/message', qr/could not be sent/);
$hackbot_result = {ok => 1};

# What the bug page is given.

Bugzilla->set_user($reader);
my $controls = Bugzilla::Comment->new($triage->id)->hackbot_feedback;
is_deeply(
  [map { $_->{id} } @{$controls->{categories}}],
  [
    qw(wrong-file wrong-cause hallucination out-of-scope not-a-bug wrong-fix
      shallow-fix wrong-severity)
  ],
  'frontend-triage comments offer its categories'
);
is_deeply(Bugzilla::Comment->new($bug_fix->id)->hackbot_feedback->{categories},
  [], 'other agents offer none');
is(Bugzilla::Comment->new($spoof->id)->hackbot_feedback,
  undef, 'no controls on a comment from anyone else');
is(Bugzilla::Comment->new($plain->id)->hackbot_feedback,
  undef, 'no controls on a Hackbot comment without metadata');

Bugzilla->set_user(Bugzilla::User->new);
is(Bugzilla::Comment->new($triage->id)->hackbot_feedback,
  undef, 'no controls for someone logged out');
Bugzilla->set_user($admin);

# Switched off.

set_params(hackbot_feedback_enabled => 0);
rate($triage, $reader, {rating => 'helpful'})->status_is(400)
  ->json_like('/message', qr/not enabled/);
Bugzilla->set_user($reader);
is(Bugzilla::Comment->new($triage->id)->hackbot_feedback,
  undef, 'no controls when switched off');
Bugzilla->set_user($admin);
set_params(hackbot_feedback_enabled => 1);

# A bug closed more than three months ago takes no feedback, like reactions.

my $closed_bug     = file_bug();
my $closed_comment = post_comment($closed_bug, $hackbot, block('bug-fix'));
Bugzilla->dbh->do(
  "UPDATE bugs SET bug_status = 'RESOLVED', resolution = 'FIXED',
          cf_last_resolved = '2020-01-01 00:00:00' WHERE bug_id = ?", undef,
  $closed_bug
);
Bugzilla->memcached->clear({table => 'bugs', id => $closed_bug});
rate($closed_comment, $reader, {rating => 'helpful'})->status_is(400)
  ->json_like('/message', qr/no longer accepts feedback/);

# The categories param.

my $check = \&Bugzilla::Extension::Hackbot::Config::check_feedback_categories;
is($check->(Bugzilla::Extension::Hackbot::Config::DEFAULT_FEEDBACK_CATEGORIES),
  '', 'the default is valid');
is($check->('{}'), '', 'no categories at all is valid');
like($check->('not json'),                qr/not valid JSON/, 'invalid JSON');
like($check->('[]'),                      qr/JSON object/,    'not an object');
like($check->('{"a": {}}'),               qr/must be a list/, 'not a list');
like($check->('{"a": [{"id": "x"}]}'),    qr/id and a label/, 'no label');
like($check->('{"a": [{"id": "x", "label": "  "}]}'),
  qr/id and a label/, 'blank label');
like($check->('{"a": [{"id": "X Y", "label": "L"}]}'),
  qr/lowercase/, 'bad id');
like(
  $check->('{"a": [{"id": "x", "label": "L"}, {"id": "x", "label": "M"}]}'),
  qr/twice/, 'duplicate id');

done_testing;
