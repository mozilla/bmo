#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Downloading all of a bug's attachments as one ZIP (attachment.cgi
# action=zip, Bugzilla::Attachment::Zip): which attachments each user gets,
# the attachment_zip_max_size cap, and what the ZIP holds.

use 5.10.1;
use strict;
use warnings;
use utf8;
use lib qw(. lib local/lib/perl5);
use Test::More;

use Bugzilla;
use Bugzilla::Attachment;
use Bugzilla::Attachment::Zip;
use Bugzilla::Bug;
use Bugzilla::Constants;
use Bugzilla::Group;
use Bugzilla::Test::Util  qw(create_bug create_group create_user);
use Encode                qw(decode);
use IO::Compress::Zip     qw(:zip_method);
use IO::Uncompress::Unzip qw($UnzipError);
use Mojo::UserAgent;
BEGIN { Bugzilla->extensions }

Bugzilla->usage_mode(USAGE_MODE_TEST);
Bugzilla->error_mode(ERROR_MODE_DIE);

my $dbh   = Bugzilla->dbh;
my $admin = Bugzilla::User->check({id => 1});
Bugzilla->set_user($admin);

# Real passwords, so the HTTP tests at the end can log in as these users.
my $PASSWORD = 'attachzip.correct.horse.BATTERY';
my $insider  = create_user('attachzip-insider@mozilla.example',  $PASSWORD);
my $attacher = create_user('attachzip-attacher@mozilla.example', $PASSWORD);
my $outsider = create_user('attachzip-outsider@mozilla.example', $PASSWORD);

# The insider group is the site's own, so the web server the HTTP tests at
# the end talk to agrees on who is an insider.
my $insiders = Bugzilla::Group->new({name => Bugzilla->params->{insidergroup}});
plan skip_all => 'insidergroup param must name a group' unless $insiders;
$dbh->do('INSERT IGNORE INTO user_group_map (user_id, group_id) VALUES (?, ?)',
  undef, $insider->id, $insiders->id);
my $secure = group_with('attachzip-secure', $insider, $attacher);

###############################################################################
# Helpers
###############################################################################

# A bug group of our own with the given members. Reused on a rerun against
# the same DB. The members are fresh users, so their group membership isn't
# read before it is set.
sub group_with {
  my ($name, @members) = @_;
  my $group = Bugzilla::Group->new({name => $name});
  return $group if $group;
  $group = create_group($name, isbuggroup => 1);
  $dbh->do('INSERT INTO user_group_map (user_id, group_id) VALUES (?, ?)',
    undef, $_->id, $group->id)
    for @members;
  return $group;
}

# A public bug, or one in $group when given. The group is set straight in the
# DB, since a group of our own has no group controls on the product.
sub new_bug {
  my ($group) = @_;
  my $bug = create_bug(
    short_desc  => 'Attachment ZIP test',
    bug_type    => 'defect',
    comment     => 'Attachment ZIP test',
    assigned_to => 'nobody@mozilla.org',
  );
  if ($group) {
    $dbh->do('INSERT INTO bug_group_map (bug_id, group_id) VALUES (?, ?)',
      undef, $bug->id, $group->id);
  }
  return Bugzilla::Bug->new($bug->id);
}

# Attaches $data to $bug as $submitter. isprivate, isobsolete, a deleted
# (zero) size and a content type other than application/octet-stream
# ($flags{mimetype}) are set straight in the DB: the point here is reading
# them, not the rules for setting them (only phab-bot may create a
# text/x-phabricator-request attachment, for one).
sub attach {
  my ($bug, $submitter, $filename, $data, %flags) = @_;
  Bugzilla->set_user($submitter);
  my $attachment = Bugzilla::Attachment->create({
    bug         => $bug,
    data        => $data,
    description => $filename,
    filename    => $filename,
    ispatch     => 0,
    isprivate   => 0,
    mimetype    => 'application/octet-stream',
  });
  Bugzilla->set_user($admin);
  my %set = (
    private  => 'isprivate = 1',
    obsolete => 'isobsolete = 1',
    deleted  => 'attach_size = 0',
  );
  $dbh->do("UPDATE attachments SET $set{$_} WHERE attach_id = ?",
    undef, $attachment->id)
    for grep { $flags{$_} } sort keys %set;
  $dbh->do('UPDATE attachments SET mimetype = ? WHERE attach_id = ?',
    undef, $flags{mimetype}, $attachment->id)
    if $flags{mimetype};
  return $attachment->id;
}

# The ids of the attachments $user would get in the ZIP of $bug.
sub zip_ids_for {
  my ($user, $bug) = @_;
  Bugzilla->set_user(Bugzilla::User->new($user->id));
  my $ids
    = [map { $_->id } @{Bugzilla::Attachment::Zip->attachments_for_bug($bug)}];
  Bugzilla->set_user($admin);
  return [sort { $a <=> $b } @$ids];
}

# name => data of every member of the ZIP in $zip_ref.
sub unzip_members {
  return _unzip($_[0], sub { local $/; readline($_[0]) // '' });
}

# name => the compression method of every member of the ZIP in $zip_ref.
sub member_methods {
  return _unzip($_[0], sub { $_[1]->{MethodID} });
}

# name => $value_of->($unzip, $header) for every member of the ZIP in $zip_ref.
sub _unzip {
  my ($zip_ref, $value_of) = @_;
  my $unzip = IO::Uncompress::Unzip->new($zip_ref) or die "unzip: $UnzipError";
  my %members;
  my $status = 1;
  while ($status > 0) {
    my $header = $unzip->getHeaderInfo;
    $members{decode('UTF-8', $header->{Name})} = $value_of->($unzip, $header);
    $status = $unzip->nextStream;
  }
  die "unzip: $UnzipError" if $status < 0;
  return \%members;
}

# The error $code dies with, or undef if it doesn't.
sub error_of {
  my ($code) = @_;
  return eval { $code->(); 1 } ? undef : $@;
}

###############################################################################
# Which attachments each user gets
###############################################################################

my $bug        = new_bug();
my $public_id  = attach($bug, $admin, 'public.txt',  "public\n");
my $private_id = attach($bug, $admin, 'private.txt', "private\n", private => 1);
my $own_id     = attach($bug, $attacher, 'own.txt',  "own\n",     private => 1);
my $obsolete_id = attach($bug, $admin, 'obsolete.txt', "old\n", obsolete => 1);
attach($bug, $admin, 'deleted.txt', "gone\n", deleted => 1);

my $secure_bug = new_bug($secure);
my $secret_id  = attach($secure_bug, $admin, 'secret.txt', "secret\n");

is_deeply(
  zip_ids_for($insider, $bug),
  [$public_id, $private_id, $own_id],
  'insider gets public and private attachments, not obsolete or deleted ones'
);
is_deeply(zip_ids_for($outsider, $bug),
  [$public_id], 'non-insider gets public attachments only');
is_deeply(
  zip_ids_for($attacher, $bug),
  [$public_id, $own_id],
  'non-insider also gets private attachments they attached'
);

# External attachments hold only a URL, so they are left out.
{
  local Bugzilla->params->{attachment_hide_content_types}
    = 'text/x-github-pull-request, text/x-phabricator-request';
  my $external = new_bug();
  my $file_id  = attach($external, $admin, 'file.txt', "file\n");
  attach(
    $external, $admin, 'pr',
    'https://github.com/mozilla/bmo/pull/1',
    mimetype => 'text/x-github-pull-request'
  );
  attach(
    $external, $admin, 'D1',
    'https://phabricator.services.mozilla.com/D1',
    mimetype => 'text/x-phabricator-request'
  );
  is_deeply(zip_ids_for($outsider, $external),
    [$file_id], 'external attachments are not in the ZIP');
}

# Privacy and obsolescence are checked again on the loaded rows, so an
# attachment made private or obsolete after get_attachments_by_bug picked its
# ids is still left out.
{
  no warnings 'redefine';
  local *Bugzilla::Attachment::get_attachments_by_bug = sub {
    Bugzilla::Attachment->new_from_list([$public_id, $private_id, $obsolete_id]);
  };
  is_deeply(zip_ids_for($outsider, $bug),
    [$public_id],
    'private and obsolete rows are dropped even when the id query let them in');
}

# attachment.cgi checks the bug with Bugzilla::Bug->check before asking for
# its attachments; a user who cannot see the bug gets nothing.
{
  Bugzilla->set_user(Bugzilla::User->new($outsider->id));
  ok(
    !eval { Bugzilla::Bug->check({id => $secure_bug->id}); 1 },
    'user outside the bug group cannot load the bug'
  );
  Bugzilla->set_user(Bugzilla::User->new($attacher->id));
  ok(eval { Bugzilla::Bug->check({id => $secure_bug->id}); 1 },
    'user in the bug group can');
  Bugzilla->set_user($admin);
}

###############################################################################
# Size cap
###############################################################################

{
  my $check_size_of = sub {
    my ($bug) = @_;
    return error_of(sub {
      Bugzilla::Attachment::Zip->check_size(
        Bugzilla::Attachment::Zip->attachments_for_bug($bug));
    });
  };
  local Bugzilla->params->{attachment_zip_max_size} = 1;

  is($check_size_of->($bug), undef, 'within the cap: no error');

  my $big = new_bug();
  attach($big, $admin, 'big.bin', 'x' x 2048);
  like($check_size_of->($big),
    qr/2\.00 KB/, 'over the cap: attachment_zip_too_large');

  like(
    $check_size_of->(new_bug()),
    qr/no attachments you can download/,
    'no attachments: attachment_zip_empty'
  );

  # datasize can be smaller than the bytes in storage, so build holds the
  # bytes it reads to the cap too.
  my $understated    = new_bug();
  my $understated_id = attach($understated, $admin, 'big.bin', 'x' x 2048);
  $dbh->do('UPDATE attachments SET attach_size = 10 WHERE attach_id = ?',
    undef, $understated_id);
  my $attachments = Bugzilla::Attachment::Zip->attachments_for_bug($understated);
  is($check_size_of->($understated), undef, 'understated size passes check_size');
  like(error_of(sub { Bugzilla::Attachment::Zip->build($attachments) }),
    qr/2\.00 KB/, 'but build stops once the bytes read pass the cap');
}

# Data that is gone by the time the ZIP is built is an error, not an empty
# member.
{
  my $vanished    = new_bug();
  my $vanished_id = attach($vanished, $admin, 'vanished.txt', "here\n");
  my $attachments = Bugzilla::Attachment::Zip->attachments_for_bug($vanished);
  $attachments->[0]->current_storage->remove_data;
  like(
    error_of(sub { Bugzilla::Attachment::Zip->build($attachments) }),
    qr/attachment $vanished_id could not be read/,
    'missing data: attachment_zip_missing_data'
  );
}

###############################################################################
# ZIP contents
###############################################################################

{
  my $dupes   = new_bug();
  my $first   = attach($dupes, $admin, 'poc.html',   "<p>one</p>\n");
  my $second  = attach($dupes, $admin, 'poc.html',   "<p>two</p>\n");
  my $unicode = attach($dupes, $admin, 'résumé.txt', "unicode\n");
  my $binary  = attach($dupes, $admin, 'blob.bin',   "\x00\xff\x01\xfe");

  my $attachments = Bugzilla::Attachment::Zip->attachments_for_bug($dupes);
  my $members     = unzip_members(Bugzilla::Attachment::Zip->build($attachments));

  is_deeply(
    $members,
    {
      "$first-poc.html"     => "<p>one</p>\n",
      "$second-poc.html"    => "<p>two</p>\n",
      "$unicode-résumé.txt" => "unicode\n",
      "$binary-blob.bin"    => "\x00\xff\x01\xfe",
    },
    'one member per attachment, named by id, with its exact data'
  );
  ok(!grep({ defined $_->{data} } @$attachments),
    'building the ZIP leaves no attachment data cached in memory');
}

# Data that is already compressed is stored as is; the rest is deflated.
{
  my $mixed = new_bug();
  my $png
    = attach($mixed, $admin, 'shot.png', 'png' x 100, mimetype => 'image/png');
  my $text
    = attach($mixed, $admin, 'log.txt', 'log' x 100, mimetype => 'text/plain');
  my $attachments = Bugzilla::Attachment::Zip->attachments_for_bug($mixed);
  is_deeply(
    member_methods(Bugzilla::Attachment::Zip->build($attachments)),
    {"$png-shot.png" => ZIP_CM_STORE, "$text-log.txt" => ZIP_CM_DEFLATE},
    'image stored, text deflated'
  );
}

###############################################################################
# Rate limit
###############################################################################

SKIP: {
  skip 'no memcached: rate limits are not enforced', 3
    unless Bugzilla->memcached->{memcached};

  local Bugzilla->params->{rate_limit_active} = 1;
  local Bugzilla->params->{rate_limit_rules}  = '{"attachment_zip":[2,60]}';
  my $user
    = create_user('attachzip-ratelimit-' . time . '@mozilla.example', $PASSWORD);
  Bugzilla->set_user($user);
  my $check = sub {
    error_of(sub { Bugzilla::Attachment::Zip->check_rate_limit });
  };
  is($check->(), undef, 'first ZIP within the limit');
  is($check->(), undef, 'second ZIP within the limit');
  like($check->(), qr/exceeded the rate limit/, 'third ZIP refused');
  Bugzilla->set_user($admin);
}

###############################################################################
# Member names cannot escape the extraction directory
###############################################################################

{
  my %cases = (
    'evil.txt'      => 'evil.txt',
    '..'            => 'attachment',
    ''              => 'attachment',
    "a\x00b\nc.txt" => 'a_b_c.txt',
    'C:evil.txt'    => 'C_evil.txt',
    'dir\\evil.txt' => 'dir_evil.txt',
    '../../evil'    => '.._.._evil',
    'a<b>c"d|e?f*g' => 'a_b_c_d_e_f_g',
    'report.txt.'   => 'report.txt',
    'notes . . '    => 'notes',
    '. .'           => 'attachment',
  );
  foreach my $filename (sort keys %cases) {
    my $label = $filename =~ s/([^ -~])/sprintf('\\x%02x', ord $1)/ger;
    my $fake  = bless {attach_id => 7, filename => $filename},
      'Bugzilla::Attachment';
    is(Bugzilla::Attachment::Zip->member_name($fake),
      "7-$cases{$filename}", "member name for '$label'");
  }

  # Attachment filenames may be 100 characters, which can be 400 UTF-8 bytes.
  my $long = bless {attach_id => 7, filename => ('界' x 99) . '.txt'},
    'Bugzilla::Attachment';
  my $name = Bugzilla::Attachment::Zip->member_name($long);
  ok(
    length(Encode::encode('UTF-8', $name)) <= 255,
    'a long multibyte name fits in 255 bytes'
  );
  like($name, qr/^7-界+\.txt$/, 'and keeps its id and extension');

  # Cut short exactly at a space, with no extension to keep: 2 bytes of
  # "7-", 252 of 界, then the space would end the name.
  my $cut = bless {attach_id => 7, filename => ('界' x 84) . ' ' . ('x' x 20)},
    'Bugzilla::Attachment';
  is(
    Bugzilla::Attachment::Zip->member_name($cut),
    '7-' . ('界' x 84),
    'shortening does not leave a trailing space'
  );
}

###############################################################################
# attachment.cgi?action=zip over HTTP, against the server test_bmo starts
###############################################################################

SKIP: {
  skip 'BZ_BASE_URL is not set: no web server to test against', 1
    unless $ENV{BZ_BASE_URL};

  # A user agent logged in as $user, or anonymous without one.
  my $agent_for = sub {
    my ($user) = @_;
    my $ua = Mojo::UserAgent->new(max_redirects => 0);
    return $ua unless $user;
    my $form  = $ua->get("$ENV{BZ_BASE_URL}index.cgi?GoAheadAndLogIn=1")->result;
    my $token = $form->dom->at('input[name="Bugzilla_login_token"]')->attr('value');
    $ua->post(
      "$ENV{BZ_BASE_URL}index.cgi" => form => {
        Bugzilla_login       => $user->login,
        Bugzilla_password    => $PASSWORD,
        Bugzilla_login_token => $token,
        GoAheadAndLogIn      => 'Log In',
      }
    );
    return $ua;
  };
  my $zip_of = sub {
    my ($ua, $bug) = @_;
    return $ua->get("$ENV{BZ_BASE_URL}attachment.cgi?action=zip&bugid=" . $bug->id)
      ->result;
  };

  my $res = $zip_of->($agent_for->($outsider), $bug);
  is($res->code,                  200, 'outsider: ZIP of a public bug is served');
  is($res->headers->content_type, 'application/zip', 'as application/zip');
  like(
    $res->headers->content_disposition,
    qr/^attachment; filename="bug-\d+-attachments\.zip"$/,
    'as a download, never inline'
  );
  is($res->headers->header('X-Content-Type-Options'), 'nosniff', 'nosniff');
  is_deeply([sort keys %{unzip_members(\$res->body)}],
    ["$public_id-public.txt"],
    'outsider: only the public attachment is in the ZIP');

  $res = $zip_of->($agent_for->($insider), $bug);
  is_deeply(
    [sort keys %{unzip_members(\$res->body)}],
    [sort "$public_id-public.txt", "$private_id-private.txt", "$own_id-own.txt"],
    'insider: public and private attachments are in the ZIP'
  );

  $res = $zip_of->($agent_for->($outsider), $secure_bug);
  isnt($res->headers->content_type // '',
    'application/zip', 'outsider: no ZIP of a bug they cannot see');
  unlike($res->body, qr/secret/, 'and no attachment data leaks');

  $res = $zip_of->($agent_for->($attacher), $secure_bug);
  is_deeply([sort keys %{unzip_members(\$res->body)}],
    ["$secret_id-secret.txt"], 'bug group member: ZIP of the bug they can see');

  $res = $zip_of->($agent_for->(), $bug);
  isnt($res->headers->content_type // '',
    'application/zip', 'anonymous: no ZIP, login is required');

  # The link is shown only when the ZIP would hold something.
  my $deleted_only = new_bug();
  attach($deleted_only, $admin, 'gone.txt', "gone\n", deleted => 1);
  my $ua       = $agent_for->($outsider);
  my $zip_link = sub {
    my ($bug) = @_;
    return $ua->get("$ENV{BZ_BASE_URL}show_bug.cgi?id=" . $bug->id)
      ->result->dom->at('a#attachments-zip-link');
  };
  my $link = $zip_link->($bug);
  ok($link, 'link shown on a bug with attachments');
  like(
    $link ? $link->attr('href') : '',
    qr{attachment\.cgi\?bugid=@{[$bug->id]}&action=zip$},
    'and it points at the ZIP of that bug'
  );
  ok(!$zip_link->($deleted_only),
    'no link when the only active attachment is deleted');
}

done_testing;
