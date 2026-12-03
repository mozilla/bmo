#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# An API key can only be used on the routes its scopes give access to. Each
# route declares the scope it needs; a route that declares none needs "*".

use strict;
use warnings;
use 5.10.1;
use lib qw( . lib local/lib/perl5 );

BEGIN {
  $ENV{LOG4PERL_CONFIG_FILE}     = 'log4perl-t.conf';
  $ENV{BUGZILLA_DISABLE_HOSTAGE} = 1;
}

use Bugzilla::Test::MockLocalconfig (urlbase => 'http://bmo.test');
use Bugzilla::Test::MockDB;
use Bugzilla::Test::MockParams (usebugaliases => 1);
use Bugzilla::Test::Util qw(create_bug create_user);

use Bugzilla::Bug;
use Bugzilla::User;
use Bugzilla::User::APIKey;

use Test2::V0;
use Test::Mojo;

create_user('automation@bmo.tld', '*');
Bugzilla->set_user(Bugzilla::User->super_user);
my $bug = create_bug(
  short_desc  => 'API key scopes',
  comment     => 'A bug to read and change',
  bug_type    => 'defect',
  assigned_to => 'nobody@mozilla.org',
);
my $id   = $bug->id;
my $user = create_user('scoped@bmo.test', '*');

sub key {
  Bugzilla::User::APIKey->create({user_id => $user->id, scopes => [@_]})->api_key;
}

my $t = Test::Mojo->new('Bugzilla::App');

sub allowed {
  my ($method, $url, $key, @body) = @_;
  $t->${\"${method}_ok"}($url => {'X-Bugzilla-API-Key' => $key}, @body)
    ->status_is(200)
    ->json_hasnt('/error');
}

sub refused {
  my ($method, $url, $key, $scope, @body) = @_;
  $t->${\"${method}_ok"}($url => {'X-Bugzilla-API-Key' => $key}, @body)
    ->status_is(401)
    ->json_is('/code', 308)
    ->content_like(qr/\Q$scope\E/);
}

my $none = key();
allowed(get => '/rest/whoami', $none);
$t->json_is('/name', 'scoped@bmo.test', 'any key can use whoami');
allowed(get => '/rest/version', $none);
refused(get => "/rest/bug/$id", $none, 'bug.read');

my $read = key('bug.read');
allowed(get => "/rest/bug/$id", $read);
refused(put => "/rest/bug/$id", $read, 'bug.write', json => {summary => 'x'});
refused(get => "/rest/bug/$id/comment", $read, 'comment.read');
refused(get => '/rest/jobqueue_status', $read, 'full access',);

my $alias = key('bug.alias');
allowed(put => "/rest/bug/$id", $alias, json => {alias => 'scoped-alias'});
is(Bugzilla::Bug->new($id)->alias, 'scoped-alias', 'bug.alias sets an alias');
refused(
  put => "/rest/bug/$id",
  $alias, 'bug.write', json => {alias => 'other-alias', summary => 'x'}
);
is(
  Bugzilla::Bug->new($id)->short_desc,
  'API key scopes',
  'but changes nothing else'
);
refused(get => "/rest/bug/$id", $alias, 'bug.read');

my $all = key('*');
allowed(put => "/rest/bug/$id", $all, json => {summary => 'Changed'});
allowed(get => '/rest/jobqueue_status', $all);

# A typo in a route would leave it to "*" keys only.
my %valid
  = (any => 1, map { $_->{name} => 1 } @{Bugzilla::User::APIKey->ALL_SCOPES});
my @declared;
my @routes = @{$t->app->routes->children};
while (my $route = shift @routes) {
  push @routes, @{$route->children};
  my $scopes = $route->pattern->defaults->{api_key_scope} // next;
  push @declared, ref $scopes ? @$scopes : $scopes;
}
ok(@declared > 50, 'routes declare scopes');
is([grep { !$valid{$_} } @declared], [], 'and every one exists');

done_testing;
