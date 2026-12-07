# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package QA::OpenAPI;

use 5.10.1;
use strict;
use warnings;

use Bugzilla;
use Bugzilla::API::OpenAPI qw(match_operation);

use JSON::Validator::Schema::OpenAPIv3;
use Mojo::URL;
use Mojo::UserAgent;
use Test::More;

use base qw(Exporter);
our @EXPORT_OK = qw(validate_responses);

# Check every REST response that $t receives against the server's OpenAPI
# document, as one test per response. Responses of operations the document
# does not describe yet are not checked, so a controller's responses start
# being checked as soon as it has a fragment.
sub validate_responses {
  my ($t) = @_;

  my ($schema, $prefix) = _schema();
  $t->ua->on(
    start => sub {
      my (undef, $tx) = @_;
      $tx->on(finish => sub { _check($schema, $prefix, shift) });
    }
  );

  return $t;
}

# The validator for the live server's spec, and the URL path its operation
# paths are relative to (/rest, or /bmo/rest when served from a directory).
# Fetched once per test file.
my ($SCHEMA, $PREFIX);

sub _schema {
  return ($SCHEMA, $PREFIX) if $SCHEMA;

  my $url  = Bugzilla->localconfig->urlbase . 'rest/openapi.json';
  my $spec = Mojo::UserAgent->new->get($url)->result->json
    or die "$url did not return the OpenAPI document\n";

  # No coercion: by default the validator accepts 2 where the spec says
  # string (and rewrites the response data in place to make it so), which
  # would hide exactly the type mistakes this check is for.
  $SCHEMA = JSON::Validator::Schema::OpenAPIv3->new($spec)->coerce({});
  $PREFIX = Mojo::URL->new($spec->{servers}[0]{url})->path->to_string;
  $PREFIX =~ s{/$}{};
  return ($SCHEMA, $PREFIX);
}

sub _check {
  my ($schema, $prefix, $tx) = @_;

  my $res = $tx->res;
  return if !$res->code;    # no response at all, which the test reports

  my $path = $tx->req->url->path->to_string;
  return if $path !~ s{^\Q$prefix\E(?=/)}{};

  my $op   = match_operation($schema->data, $tx->req->method, $path) or return;
  my $name = uc($op->{method}) . " $op->{path} " . $res->code;

  my $responses = $schema->data->{paths}{$op->{path}}{$op->{method}}{responses};
  if (!$responses->{$res->code} && !$responses->{default}) {
    fail("OpenAPI: $name is a documented response");
    return;
  }

  my $body   = $res->body;
  my @errors = $schema->validate_response(
    [$op->{method}, $op->{path}, $res->code],
    {
      body => sub {
        return {
          exists       => length($body) ? 1 : 0,
          value        => $res->json,
          content_type => $res->headers->content_type // '',
        };
      },
    }
  );

  ok(!@errors, "OpenAPI: $name matches the documented response")
    or diag join "\n", map {"  $_"} @errors;
}

1;

__END__

=head1 NAME

QA::OpenAPI - Check REST responses in the QA tests against the OpenAPI spec

=head1 SYNOPSIS

  use QA::OpenAPI qw(validate_responses);

  my $t = validate_responses(Test::Mojo->new());

=head1 DESCRIPTION

F<t/api-openapi.t> checks that every route of a documented controller is in
the spec. This module checks that the schemas are right too: every response
the C<rest_*.t> tests receive from a documented operation is validated
against that operation's response in C</rest/openapi.json>, as served by the
server under test. A mismatch fails the test and lists each wrong field by
its JSON pointer.

Operations are matched to requests with
L<Bugzilla::API::OpenAPI/match_operation>.

=cut
