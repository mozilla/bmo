# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# Bug 2104687: Bugzilla::Mailer::set_email_parts builds the body of bugmail,
# request nags and idle group member emails. It once croaked on single-part
# (plain text) emails, which silently dropped every nag in the child process.

use 5.10.1;
use strict;
use warnings;

use lib qw(. lib local/lib/perl5);
use Test::More;
use Email::MIME;

use Bugzilla::Mailer;

sub part {
  my ($type, $body) = @_;
  return Email::MIME->create(
    attributes =>
      {content_type => $type, charset => 'UTF-8', encoding => 'quoted-printable'},
    body_str => $body,
  );
}

my $header
  = "From: bugzilla\@example.com\nTo: user\@example.com\nSubject: test\n\n";

my $text = "caf\N{LATIN SMALL LETTER E WITH ACUTE}";

subtest 'single text part' => sub {
  my $email = Email::MIME->new($header);
  set_email_parts($email, [part('text/plain', $text)]);

  like $email->header('Content-Type'), qr{^text/plain; charset="?UTF-8"?$},
    'content type is text/plain with UTF-8 charset';
  is scalar($email->subparts), 0,     'not wrapped in a multipart';
  is $email->body_str,         $text, 'body decodes as UTF-8';
};

subtest 'text and html parts' => sub {
  my $email = Email::MIME->new($header);
  set_email_parts($email,
    [part('text/plain', 'plain'), part('text/html', '<p>html</p>')]);

  like $email->header('Content-Type'), qr{^multipart/alternative},
    'content type is multipart/alternative';
  is_deeply [map { $_->content_type =~ m{^([^;]+)} } $email->subparts],
    ['text/plain', 'text/html'], 'both parts kept in order';
};

done_testing;
