# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.
use 5.10.1;
use strict;
use warnings;
use lib qw( . lib local/lib/perl5 );
use Test::More;
use Test2::Tools::Mock;
use Try::Tiny;
use Capture::Tiny qw(capture_merged);

BEGIN {
  $ENV{LOCALCONFIG_ENV} = 'BMO';
  $ENV{BMO_db_driver}   = 'sqlite';
  $ENV{BMO_db_name}     = ':memory:';
}

use Bugzilla::Test::MockParams;
use Bugzilla::Test::Util qw(create_user);

use Bugzilla;
BEGIN { Bugzilla->extensions }


isa_ok(Bugzilla->dbh, 'Bugzilla::DB::Sqlite');

use ok 'Bugzilla::Install';
use ok 'Bugzilla::Install::DB';

my $lives_ok = sub {
  my ($desc, $code) = @_;
  my $output;
  try {
    $output = capture_merged { $code->() };
    pass($desc);
  }
  catch {
    diag $_;
    fail($desc);
  };
};

my $output = '';
$lives_ok->(
  'bz_setup_database' => sub {
    Bugzilla->dbh->bz_setup_database;
  }
);

$lives_ok->(
  'bz_populate_enum_tables' => sub {

    # Populate the tables that hold the values for the <select> fields.
    Bugzilla->dbh->bz_populate_enum_tables();
  }
);

$lives_ok->(
  'update_fielddefs_definition' => sub {
    Bugzilla::Install::DB::update_fielddefs_definition();
  }
);

$lives_ok->(
  'populate_field_definitions' => sub {
    Bugzilla::Field::populate_field_definitions();
  }
);

$lives_ok->(
  'init_workflow' => sub {
    Bugzilla::Install::init_workflow();
  }
);

$lives_ok->(
  'update_table_definitions' => sub {
    Bugzilla::Install::DB->update_table_definitions({});
  }
);

$lives_ok->(
  'update_system_groups' => sub {
    Bugzilla::Install::update_system_groups();
  }
);

# "Log In" as the fake superuser who can do everything.
Bugzilla->set_user(Bugzilla::User->super_user);

$lives_ok->(
  'update_settings' => sub {
    Bugzilla::Install::update_settings();
  }
);

subtest 'update_settings removes obsolete api_key_only setting' => sub {
  my $dbh = Bugzilla->dbh;

  # Recreate the setting and a user choice for it, as on an old installation.
  Bugzilla::User::Setting::add_setting({
    name     => 'api_key_only',
    options  => ['on', 'off'],
    default  => 'off',
    category => 'API',
    silently => 1,
  });
  my $user = create_user('api-key-only@example.com', '*');
  $dbh->do(
    q{INSERT INTO profile_setting (user_id, setting_name, setting_value)
      VALUES (?, 'api_key_only', 'on')}, undef, $user->id
  );

  # Table => column holding the setting name.
  my %name_column = (
    setting         => 'name',
    setting_value   => 'name',
    profile_setting => 'setting_name',
  );
  my $count_rows = sub {
    return {
      map {
        $_ =>
          scalar $dbh->selectrow_array(
          "SELECT COUNT(*) FROM $_ WHERE $name_column{$_} = 'api_key_only'")
      } keys %name_column
    };
  };

  is_deeply(
    $count_rows->(),
    {setting => 1, setting_value => 2, profile_setting => 1},
    'api_key_only rows exist before update_settings'
  );

  foreach my $run ('first run removes them', 'second run is a no-op') {
    $lives_ok->("update_settings: $run" => \&Bugzilla::Install::update_settings);
    is_deeply(
      $count_rows->(),
      {setting => 0, setting_value => 0, profile_setting => 0},
      "no api_key_only rows after update_settings: $run"
    );
  }
};

subtest 'sql_iposition' => sub {
  my $dbh = Bugzilla->dbh;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };

  my $position = sub {
    return scalar $dbh->selectrow_array(
      'SELECT ' . $dbh->sql_iposition('?', '?'), undef, @_);
  };

  # SQLite's version takes the text first, so that is the bind order.
  is($position->('Foobar', 'BAR'), 4,     'ignores case');
  is($position->('foobar', 'baz'), 0,     'no match');
  is($position->(undef,    'bar'), undef, 'NULL text gives NULL');
  is($position->('foobar', undef), undef, 'NULL fragment gives NULL');
  is_deeply(\@warnings, [], 'no warnings');
};

SKIP: {
  skip 'default product cannot be created without default assignee', 1;
  $lives_ok->(
    'create_default_product' => sub {
      Bugzilla::Install::create_default_product();
    }
  );
}

done_testing;
