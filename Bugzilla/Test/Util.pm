# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Test::Util;

use 5.10.1;
use strict;
use warnings;

use base qw(Exporter);
our @EXPORT = qw(create_user create_bug create_group create_oauth_client
  issue_api_key mock_useragent_tx set_flag_activity_cutoff);

use Bugzilla::Group;
use Bugzilla::User;
use Bugzilla::Bug;
use Bugzilla::User::APIKey;
use Bugzilla::Util qw(generate_random_password);
use Mojo::Message::Response;
use Sys::Hostname;
use Test2::Tools::Mock qw(mock);

use Type::Params -all;
use Types::Standard -types;

our $Product   = 'Firefox';
our $Component = 'General';
our $Version   = 'unspecified';
our $Priority  = 'P1';

sub create_user {
  my ($login, $password, %extra) = @_;
  require Bugzilla;
  my $user = Bugzilla::User->new({name => $login});
  return $user if $user;
  return Bugzilla::User->create({
    login_name    => $login,
    cryptpassword => $password,
    disabledtext  => "",
    disable_mail  => 0,
    extern_id     => undef,
    %extra,
  });
}

sub create_group {
  my ($group, %extra) = @_;
  require Bugzilla;
  return Bugzilla::Group->create({
    name        => $group,
    description => "$group Group Description",
    %extra,
  });
}

sub create_oauth_client {
  my ($description, $scopes) = @_;
  my $dbh = Bugzilla->dbh;

  my $id     = generate_random_password(20);
  my $secret = generate_random_password(40);

  $dbh->do('INSERT INTO oauth2_client (client_id, description, secret, hostname) VALUES (?, ?, ?, ?)',
    undef, $id, $description, $secret, hostname());

  my $client_data
    = $dbh->selectrow_hashref('SELECT * FROM oauth2_client WHERE client_id = ?',
    undef, $id);

  foreach my $scope (@{$scopes}) {
    my $scope_id
      = $dbh->selectrow_array('SELECT id FROM oauth2_scope WHERE name = ?',
      undef, $scope);
    if (!$scope_id) {
      die "Scope $scope not found";
    }
    $dbh->do(
      'INSERT INTO oauth2_client_scope (client_id, scope_id) VALUES (?, ?)',
      undef, $client_data->{id}, $scope_id
    );
  }

  $client_data->{scopes} = $scopes;

  return $client_data;
}

sub issue_api_key {
  my ($login, $given_api_key) = @_;
  my $user = Bugzilla::User->check({name => $login});

  my $params = {
    user_id     => $user->id,
    description => 'Bugzilla::Test::Util::issue_api_key',
    api_key     => $given_api_key,
    scopes      => ['*'],
  };

  if ($given_api_key) {
    return Bugzilla::User::APIKey->create_special($params);
  }
  else {
    return Bugzilla::User::APIKey->create($params);
  }
}

# Flag changes up to $when are read from bugs_activity, later ones from
# flag_activity: see Bugzilla::FlagActivity->cutoff. checksetup sets it to the
# time it ran, after the fixed dates of most tests.
sub set_flag_activity_cutoff {
  my ($when) = @_;
  my $dbh = Bugzilla->dbh;
  $dbh->do('DELETE FROM flag_activity_migration');
  $dbh->do('INSERT INTO flag_activity_migration (cutoff) VALUES (?)',
    undef, $when);
  delete Bugzilla->request_cache->{flag_activity_cutoff};
}

sub create_bug {
  state $check = compile_named(
    short_desc => Str,
    product    => Str,
    {
      default => sub {$Product}
    },
    component => Str,
    {
      default => sub {$Component}
    },
    bug_type => Str,
    {default => '--'},
    bug_severity => Str,
    {default => 'normal'},
    groups => ArrayRef [Str],
    {
      default => sub { [] }
    },
    op_sys => Str,
    {default => 'Unspecified'},
    rep_platform => Str,
    {default => 'Unspecified'},
    version => Str,
    {
      default => sub {$Version}
    },
    keywords => ArrayRef [Str],
    {
      default => sub { [] }
    },
    cc => ArrayRef [Str],
    {
      default => sub { [] }
    },
    comment   => Str,
    dependson => Str,
    {default => ""},
    blocked => Str,
    {default => ""},
    regressed_by => Str,
    {default => ""},
    regresses => Str,
    {default => ""},
    assigned_to => Str,
    bug_mentors => ArrayRef [Str],
    {
      default => sub { [] }
    },
    priority => Str,
    {
      default => sub {$Priority}
    }
  );
  my ($option) = $check->(@_);

  return Bugzilla::Bug->create($option);
}

sub _json_content_type { $_->headers->content_type('application/json') }

sub mock_useragent_tx {
  my ($body, $modify) = @_;
  $modify //= \&_json_content_type;

  my $res = Mojo::Message::Response->new;
  $res->code(200);
  $res->body($body);
  if ($modify) {
    local $_ = $res;
    $modify->($res);
  }

  return mock({result => $res});
}

1;
