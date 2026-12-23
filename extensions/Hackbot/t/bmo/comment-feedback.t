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

use HTTP::Response;
use JSON qw(decode_json);
use Test::More;
use Test::Mojo;

# What would have been sent to Hackbot, as [type, body], and what Hackbot
# answers. The real method is tested on its own at the end.
my @sent;
my $hackbot_result  = {ok => 1};
my $submit_feedback = \&Bugzilla::Extension::Hackbot::Client::submit_feedback;
{
  no warnings 'redefine';
  *Bugzilla::Extension::Hackbot::Client::submit_feedback = sub {
    my ($self, $type, $feedback) = @_;
    push @sent, [$type, $feedback];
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

my $run_id = '550e8400-e29b-41d4-a716-446655440000';

sub block {
  my ($agent, $action) = @_;
  $action //= 42;
  return join("\n",
    '---',             'hackbot:', "  run: $run_id", "  action: $action",
    "  agent: $agent", '---',      '',               'The failure is here.');
}

sub feedback {
  my ($type, $comment, $user, $body) = @_;
  return $t->post_ok(
    '/rest/hackbot/comment_feedback/' . $comment->id . "/$type" =>
      ($user ? api_headers($user) : {}) => json => $body);
}

sub rate {
  my ($comment, $user, $body) = @_;
  return feedback('rating', $comment, $user, $body);
}

sub remark {
  my ($comment, $user, $body) = @_;
  return feedback('comment', $comment, $user, $body);
}

my $bug_id  = file_bug();
my $triage  = post_comment($bug_id, $hackbot, block('frontend-triage'));
my $bug_fix = post_comment($bug_id, $hackbot, block('bug-fix'));
my $spoof   = post_comment($bug_id, $other,   block('frontend-triage'));
my $plain   = post_comment($bug_id, $hackbot, 'No metadata here.');

# Ratings.

my $identity
  = {provider => 'bugzilla', id => '' . $reader->id, nick => $reader->nick};

@sent = ();
rate($triage, $reader, {rating => 'helpful'})->status_is(200)
  ->json_is('/rating', 'helpful');
is_deeply(
  \@sent,
  [[
    'rating',
    {
      run_id    => $run_id,
      action_id => 42,
      identity  => $identity,
      rating    => 'helpful',
    }
  ]],
  'a rating is sent with the run and action it belongs to'
);

@sent = ();
rate($triage, $reader, {rating => 'not_helpful'})->status_is(200);
is($sent[0][1]{rating}, 'not_helpful', 'the rating can be changed');

# Comments. Hackbot takes only text, so categories are written into it.

@sent = ();
remark($triage, $reader, {text => "  It edited the wrong file.  \n"})
  ->status_is(200);
is_deeply(
  \@sent,
  [[
    'comment',
    {
      run_id    => $run_id,
      action_id => 42,
      identity  => $identity,
      text      => 'It edited the wrong file.',
    }
  ]],
  'text is trimmed and sent, with no rating needed'
);

@sent = ();
remark($triage, $reader,
  {categories => ['wrong-cause', 'wrong-file'], text => 'See bug 1.'})
  ->status_is(200);
is(
  $sent[0][1]{text},
  "What went wrong: Wrong file, Wrong root cause\n\nSee bug 1.",
  'categories come first, in the order they are offered'
);

@sent = ();
remark($triage, $reader, {categories => ['wrong-file']})->status_is(200);
is(
  $sent[0][1]{text},
  'What went wrong: Wrong file',
  'categories need no text'
);

@sent = ();
remark($bug_fix, $reader, {text => 'Wrong tree.'})
  ->status_is(200, 'an agent with no categories still takes text');

# Hackbot's action IDs are integers.

my $odd_action
  = post_comment($bug_id, $hackbot, block('bug-fix', '3f2a9c1e'));
@sent = ();
rate($odd_action, $reader, {rating => 'helpful'})->status_is(200);
is($sent[0][1]{run_id},    $run_id, 'feedback is sent for the run ...');
is($sent[0][1]{action_id}, undef,   '... without an action ID it would refuse');

# Invalid requests send nothing.

@sent = ();
rate($triage, $reader, {rating => $_})->status_is(400)
  ->json_like('/message', qr/rating/)
  foreach 'great', '', undef;
remark($triage, $reader, {categories => ['bogus']})->status_is(400)
  ->json_like('/message', qr/unknown category/);
remark($bug_fix, $reader, {categories => ['wrong-file']})
  ->status_is(400, 'an agent with no categories takes none');
remark($triage, $reader, {text => 'x' x 2001})->status_is(400)
  ->json_like('/message', qr/2000/);
remark($triage, $reader, {text => '  ', categories => []})->status_is(400)
  ->json_like('/message', qr/required/);
rate($spoof, $reader, {rating => 'helpful'})->status_is(400)
  ->json_like('/message', qr/Only comments written by Hackbot/);
remark($spoof, $reader, {text => 'Hi.'})->status_is(400)
  ->json_like('/message', qr/Only comments written by Hackbot/);
rate($plain, $reader, {rating => 'helpful'})
  ->status_is(400, 'a Hackbot comment without metadata takes no feedback');
rate($triage, undef, {rating => 'helpful'})->status_is(401);
remark($triage, undef, {text => 'Hi.'})->status_is(401);
is(scalar @sent, 0, 'nothing is sent for a refused request');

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
remark($secure_comment, $admin, {text => 'Hi.'})->json_is('/error', 1)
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
  ->json_like('/message', qr/Your rating could not be sent/);
remark($triage, $reader, {text => 'Hi.'})->status_is(502)
  ->json_like('/message', qr/Your details could not be sent/);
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

# The request to Hackbot, as its /feedback/{source}/{rating,comment} endpoints
# take it (mozilla/ai-dev#7840).

package FakeUA {

  sub new {
    my ($class, $code) = @_;
    return bless {code => $code, requests => []}, $class;
  }

  sub post {
    my ($self, $url, %args) = @_;
    push @{$self->{requests}}, {url => $url, %args};
    return HTTP::Response->new($self->{code});
  }
}

my $ua     = FakeUA->new(204);
my $client = Bugzilla::Extension::Hackbot::Client->new(
  base_url => 'https://hackbot.test/',
  api_key  => 'sekrit',
  ua       => $ua
);
my $body = {run_id => $run_id, action_id => 42, text => 'na' . chr(0xef) . 've'};

is_deeply($client->$submit_feedback('comment', $body),
  {ok => 1}, '204 No Content is a success');
$client->$submit_feedback('rating', {});
my ($comment_request, $rating_request) = @{$ua->{requests}};
is(
  $comment_request->{url},
  'https://hackbot.test/feedback/bugzilla/comment',
  'comment endpoint'
);
is(
  $rating_request->{url},
  'https://hackbot.test/feedback/bugzilla/rating',
  'rating endpoint'
);
is($comment_request->{'X-API-Key'},    'sekrit',           'the key is sent');
is($comment_request->{'Content-Type'}, 'application/json', 'as JSON');
is_deeply(decode_json($comment_request->{Content}), $body, 'the body is intact');
like($comment_request->{Content}, qr/"action_id":42\b/, 'IDs are numbers');

$ua->{code} = 422;
my $refused = $client->$submit_feedback('rating', {});
ok(!$refused->{ok}, 'a refusal is a failure');
is($refused->{status}, 422, '... with its status');

done_testing;
