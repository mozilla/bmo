# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::BMO::GitHubUserMap;

use 5.10.1;
use strict;
use warnings;

use Bugzilla::User;

# Bugzilla has no way of knowing which GitHub account belongs to which
# Bugzilla account, so we import that relationship from an SRE-managed
# BigQuery dataset. This module owns both ends of the resulting
# `github_user_map` table: extensions/BMO/bin/sync_github_users.pl writes it
# nightly via sync_mappings(), and the GitHub pull request webhook reads it
# via get_user() to decide who to assign a bug to. Each row also records the
# person's manager.
#
# GitHub logins are case-insensitive, so every username is normalised with
# lc() before it is stored or looked up. Do not rely on the database
# collation to do this for us; it differs between the supported databases.

# Columns copied from the sync, besides the username that identifies the row.
use constant SYNCED_COLUMNS => qw(user_id manager_email manager_user_id);

# Return the Bugzilla::User linked to a GitHub username, or undef if the
# username is unknown or the linked account can no longer be used.
sub get_user {
  my ($class, $github_username) = @_;

  return undef if !defined $github_username || $github_username eq '';

  my $user_id
    = Bugzilla->dbh->selectrow_array(
    'SELECT user_id FROM github_user_map WHERE github_username = ?',
    undef, lc $github_username);
  return undef if !$user_id;

  # Disabled accounts are kept in the table rather than deleted so that
  # re-enabling an account takes effect immediately instead of waiting for
  # the next nightly sync.
  my $user = Bugzilla::User->new({id => $user_id, cache => 1});
  return undef if !$user || !$user->is_enabled;

  return $user;
}

# Return the enabled Bugzilla::User who uses $ldap_email as their Duo username,
# or undef if there is none. One person can enroll several accounts, and nothing
# says which is their main one, so more than one match also returns undef.
sub get_user_by_ldap_email {
  my ($class, $ldap_email) = @_;

  my $user_ids = Bugzilla->dbh->selectcol_arrayref(
    "SELECT profiles.userid
       FROM profile_mfa
            INNER JOIN profiles ON profiles.userid = profile_mfa.user_id
      WHERE profile_mfa.name = 'user'
            AND LOWER(profile_mfa.value) = ?
            AND profiles.mfa = 'Duo'
            AND profiles.is_enabled = 1", undef, lc $ldap_email
  );
  return undef if @{$user_ids} != 1;

  return Bugzilla::User->new({id => $user_ids->[0], cache => 1});
}

# Replace the contents of github_user_map with $mappings, a hashref of
# GitHub username => {user_id, manager_email, manager_user_id}, where both
# manager values may be undef. Rows that are already correct are left
# alone so that last_updated stays meaningful and the nightly run does not
# rewrite the whole table. Returns a hashref of counts.
sub sync_mappings {
  my ($class, $mappings, $options) = @_;
  $options ||= {};

  my $dbh   = Bugzilla->dbh;
  my %stats = (added => 0, updated => 0, removed => 0, unchanged => 0);

  # Normalise before comparing so that a case-only change in the source data
  # is not mistaken for a new account.
  my %wanted = map { lc($_) => $mappings->{$_} } keys %{$mappings};

  $dbh->bz_start_transaction;

  my $rows
    = $dbh->selectall_arrayref(
    'SELECT id, github_username, user_id, manager_email, manager_user_id
       FROM github_user_map ORDER BY id', {Slice => {}}
    );

  # Rows are keyed by lc() to match %wanted, which means two rows differing
  # only in case collapse into one. That cannot happen on a database whose
  # collation is case-insensitive, but the unique index is on the raw column
  # and PostgreSQL does distinguish them, so drop the extras instead of
  # leaving a row that is never updated and never deleted. The ORDER BY above
  # makes the oldest row the one that survives.
  my %existing;
  my @collisions;
  foreach my $row (@{$rows}) {
    my $username = lc $row->{github_username};
    if (exists $existing{$username}) {
      push @collisions, $row;
      next;
    }
    $existing{$username} = $row;
  }

  foreach my $row (@collisions) {
    $stats{removed}++;
    next if $options->{dry_run};
    $dbh->do('DELETE FROM github_user_map WHERE id = ?', undef, $row->{id});
  }

  foreach my $username (sort keys %wanted) {
    my $row    = $existing{$username};
    my @values = @{$wanted{$username}}{+SYNCED_COLUMNS};

    if (!$row) {
      $stats{added}++;
      next if $options->{dry_run};
      $dbh->do(
        'INSERT INTO github_user_map
           (github_username, user_id, manager_email, manager_user_id, last_updated)
         VALUES (?, ?, ?, ?, NOW())', undef, $username, @values
      );
    }
    # A row written before usernames were normalised may still be stored in
    # mixed case. get_user() looks up the lowercased name, which a
    # case-sensitive database would never match, so rewrite it.
    elsif ($row->{github_username} ne $username
      || _row_differs($row, $wanted{$username}))
    {
      $stats{updated}++;
      next if $options->{dry_run};
      $dbh->do(
        'UPDATE github_user_map
            SET github_username = ?, user_id = ?, manager_email = ?,
                manager_user_id = ?, last_updated = NOW()
          WHERE id = ?', undef, $username, @values, $row->{id}
      );
    }
    else {
      $stats{unchanged}++;
    }
  }

  foreach my $username (sort keys %existing) {
    next if exists $wanted{$username};
    $stats{removed}++;
    next if $options->{dry_run};
    $dbh->do('DELETE FROM github_user_map WHERE id = ?',
      undef, $existing{$username}->{id});
  }

  $dbh->bz_commit_transaction;

  return \%stats;
}

# People change managers, and managers gain and lose Bugzilla accounts, so every
# imported column is compared. The manager columns are nullable.
sub _row_differs {
  my ($row, $wanted) = @_;

  foreach my $column (SYNCED_COLUMNS) {
    return 1 if ($row->{$column} // '') ne ($wanted->{$column} // '');
  }
  return 0;
}

1;

__END__

=head1 NAME

Bugzilla::Extension::BMO::GitHubUserMap - GitHub to Bugzilla account mapping

=head1 SYNOPSIS

  use Bugzilla::Extension::BMO::GitHubUserMap;

  my $user = Bugzilla::Extension::BMO::GitHubUserMap->get_user('octocat');

  my $stats = Bugzilla::Extension::BMO::GitHubUserMap->sync_mappings(
    {
      octocat => {
        user_id         => 42,
        manager_email   => 'manager@example.com',
        manager_user_id => 43,
      }
    },
    {dry_run => 0}
  );

=head1 METHODS

=over

=item C<get_user($github_username)>

Returns the enabled C<Bugzilla::User> linked to C<$github_username>, or
C<undef> if there is no mapping or the linked account is disabled. The
username is matched case-insensitively.

=item C<get_user_by_ldap_email($ldap_email)>

Returns the enabled C<Bugzilla::User> whose Duo username is C<$ldap_email>, or
C<undef> if no account, or more than one, matches.

=item C<sync_mappings($mappings, $options)>

Makes C<github_user_map> match C<$mappings>, a hashref of GitHub username to a
hashref with the keys C<user_id>, C<manager_email> and C<manager_user_id>,
inside a single transaction. Pass C<< {dry_run => 1} >> to count the changes
without making them. Returns a hashref with the keys
C<added>, C<updated>, C<removed> and C<unchanged>. Rows whose usernames
differ only in case are collapsed to one, with the rest counted as removed,
and a surviving row stored in mixed case is lowercased and counted as
updated.

=back

=cut
