#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.
use strict;
use warnings;
use 5.10.1;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla::Test::MockLocalconfig (urlbase => 'http://bmo.test/');
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams;

use Test2::V0;
use Test::Mojo;

use JSON::Validator::Schema::OpenAPIv3;
use Mojolicious::Routes;

use Bugzilla::API::OpenAPI qw(coverage match_operation openapi_path);

my $t = Test::Mojo->new('Bugzilla::App');

# Every kind of Mojo placeholder becomes an OpenAPI {name}, including the
# ones contributed by parent routes.
{
  my $r     = Mojolicious::Routes->new;
  my $under = $r->under('/rest')->under('/thing');
  my %path  = (
    '/:product/*component'      => '/rest/thing/{product}/{component}',
    '/#id/history'              => '/rest/thing/{id}/history',
    '/comment/<comment_id:num>' => '/rest/thing/comment/{comment_id}',
    '/'                         => '/rest/thing',
  );
  foreach my $pattern (sort keys %path) {
    is(openapi_path($under->get($pattern)), $path{$pattern}, "path of $pattern");
  }
}

# Separate statements rather than one chain: t/critic.t limits chain length.
$t->get_ok('/rest/openapi.json');
$t->status_is(200);
$t->header_like('Content-Type' => qr{^application/json\b});
$t->header_is('Access-Control-Allow-Origin' => '*');
$t->json_like('/openapi' => qr/^3\.0\./);
$t->json_is('/servers/0/url' => 'http://bmo.test/rest');
$t->json_is('/info/version'  => Bugzilla::Constants::BUGZILLA_VERSION);
$t->json_is(
  '/paths/~1component~1{product}~1{component}/get/operationId' => 'getComponent');
$t->json_is('/components/securitySchemes/ApiKey/name' => 'X-BUGZILLA-API-KEY');

my $spec = $t->tx->res->json;

# The spec is a valid OpenAPI 3.0 document, with every $ref resolvable.
is([map {"$_"} @{JSON::Validator::Schema::OpenAPIv3->new($spec)->errors}],
  [], 'the spec validates against the OpenAPI 3.0 schema');

# operationIds are unique across all fragments.
my %operation_ids;
foreach my $item (values %{$spec->{paths}}) {
  foreach my $op (grep { ref eq 'HASH' && $_->{operationId} } values %$item) {
    $operation_ids{$op->{operationId}}++;
  }
}
is([grep { $operation_ids{$_} > 1 } sort keys %operation_ids],
  [], 'operationIds are unique');

# Parameters from wildcard placeholders (*name) are marked as able to
# contain a /, and requests are matched to operations the way the router
# matches them.
my $component_path = $spec->{paths}{'/component/{product}/{component}'};
is($component_path->{'x-multi-segment-parameters'},
  ['component'], 'a wildcard component may contain a /');
is($spec->{paths}{'/component/{product}'}{'x-multi-segment-parameters'},
  ['product'], 'a wildcard product may contain a /');
ok(!exists $spec->{paths}{'/component'}{'x-multi-segment-parameters'},
  'a path without wildcards is not marked');
{
  my %match = (
    'GET /component/Firefox/General' => 'get /component/{product}/{component}',
    'PUT /component/Firefox/A/B'     => 'put /component/{product}/{component}',
    'POST /component/Fire/fox'       => 'post /component/{product}',
    'GET /component'                 => 'get /component',
    'DELETE /component/Firefox/A'    => undef,
    'GET /nowhere'                   => undef,
  );
  foreach my $request (sort keys %match) {
    my $op = match_operation($spec, split / /, $request);
    is($op && "$op->{method} $op->{path}", $match{$request}, "match $request");
  }

  my @templates = qw(/bug/{id} /bug/{id}/comment /bug/{id}/{field});
  my $bugs      = {paths => {map { $_ => {get => {}} } @templates}};
  is(match_operation($bugs, 'GET', '/bug/1/comment')->{path},
    '/bug/{id}/comment', 'literal segments win over parameters');
  is(match_operation($bugs, 'GET', '/bug/1/cc')->{path},
    '/bug/{id}/{field}', 'a parameter matches one segment');
  is(match_operation($bugs, 'GET', '/bug/1/cc/x'),
    undef, 'a parameter does not match several segments');
}

# A controller with a fragment must describe exactly the routes it has.
my $report = coverage($t->app->routes);
ok($report->{'Bugzilla::API::V1::Component'}, 'Component has a fragment');
foreach my $module (sort keys %$report) {
  my $entry = $report->{$module};
  is($entry->{undocumented}, [], "$module: every route is described")
    or diag "add them to $entry->{file}";
  is($entry->{unrouted}, [], "$module: every operation described has a route")
    or diag "remove them from $entry->{file}, or fix their paths";
}

# The explorer page mounts Swagger UI on the spec, under the CSP, with only
# first-party scripts (no inline code for Swagger UI).
$t->get_ok('/docs/en/api-explorer');
$t->status_is(200);
foreach my $selector (
  '#api-explorer[data-spec-url="/rest/openapi.json"]',
  'script[src$="/js/lib/swagger-ui/swagger-ui-bundle.js"]',
  'script[src$="/js/api-explorer.js"]',
  'link[href$="/js/lib/swagger-ui/swagger-ui.css"]',
  )
{
  $t->element_exists($selector);
}

# Try it out sends its requests to /rest on the same origin.
$t->header_like('Content-Security-Policy' => qr/connect-src[^;]*'self'/);

done_testing;
