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

use Bugzilla::Test::MockDB;
use Bugzilla;
use Scalar::Util qw(refaddr);
use Test2::V0;

# Bug 2103117: a column added by checksetup.pl in another process must be
# visible to a long-running worker on its next request.

my $dbh = Bugzilla->dbh;
is($dbh->bz_column_info('bugs', 'cf_schema_reload'),
  undef, 'column is unknown before the schema changes');

my $parsed = $dbh->_bz_real_schema;
Bugzilla->clear_request_cache();
is(refaddr(Bugzilla->dbh->_bz_real_schema),
  refaddr($parsed), 'an unchanged schema is not parsed again');

# Simulate another process updating the stored schema.
my $row
  = $dbh->selectrow_arrayref('SELECT schema_data, version FROM bz_schema');
my $schema = $dbh->_bz_schema->deserialize_abstract(@$row);
$schema->set_column('bugs', 'cf_schema_reload', {TYPE => 'MEDIUMTEXT'});
$dbh->do('UPDATE bz_schema SET schema_data = ?',
  undef, $schema->serialize_abstract);
Bugzilla->memcached->clear({key => 'bz_schema'});
Bugzilla->memcached->clear({key => 'bz_schema_digest'});

is($dbh->bz_column_info('bugs', 'cf_schema_reload'),
  undef, 'the stored schema is checked only once per request');

# Start a new request, as Bugzilla::App does.
Bugzilla->clear_request_cache();
my $next_dbh = Bugzilla->dbh;

is(refaddr($next_dbh), refaddr($dbh), 'the handle persists across requests');
ok($next_dbh->bz_column_info('bugs', 'cf_schema_reload'),
  'the next request sees the new column');

done_testing;
