#!/usr/bin/env perl
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

=head1 NAME

sync_github_users.pl - Import the GitHub to Bugzilla account mapping

=head1 DESCRIPTION

SRE maintain a BigQuery table of Mozilla staff,
C<moz-fx-data-shared-prod.mozcloud.person_api_staff_members>, that records each
person's GitHub and Bugzilla accounts. Contributors who are not staff are not in
it. This script is meant to run nightly: it reads that
dataset and mirrors it into the local C<github_user_map> table so that
request-time code (notably the GitHub pull request webhook in
L<Bugzilla::API::V1::Github>) can resolve a pull request author to a Bugzilla
user without ever calling BigQuery itself.

Each person's manager is imported too: always by LDAP address, and linked to a
Bugzilla account when the manager has one.

=head1 SYNOPSIS

  perl extensions/BMO/bin/sync_github_users.pl [options]

  Options:
    -d, --debug      Print each row and extra progress information
    -n, --dry-run    Report what would change without writing to the database
    -q, --quiet      Suppress all output
    -t, --test       Talk to a local BigQuery emulator without authenticating

=cut

use 5.10.1;
use strict;
use warnings;
use lib qw(. lib local/lib/perl5);

use Bugzilla;
use Bugzilla::Constants;
use Bugzilla::User;
use Bugzilla::Util qw(trim);

use Bugzilla::Extension::BMO::GitHubUserMap;

use HTTP::Headers;
use HTTP::Request;
use LWP::UserAgent::Determined;
use Mojo::JSON qw(decode_json encode_json false);
use Mojo::URL;
use Mojo::Util qw(getopt);

# Columns we expect in the SRE-managed table. They are named here rather than
# made into parameters because renaming a column is a schema change that needs
# a code review anyway, and a typo in a parameter would only show up at 2am.
use constant GITHUB_USERNAME_COLUMN => 'github_username';
use constant BUGZILLA_EMAIL_COLUMN  => 'bugzilla_email';

# Both hold primary LDAP addresses: manager_email is the email of another row.
use constant EMAIL_COLUMN         => 'email';
use constant MANAGER_EMAIL_COLUMN => 'manager_email';

# A lowercased GitHub login: ASCII letters, digits and hyphens, at most 39
# characters. The underscore admits Enterprise Managed User logins, which end
# in _shortcode. Without /a, \w would also match accented letters.
use constant GITHUB_LOGIN_RE => qr/^[\w-]{1,39}\z/a;

# BigQuery caps a single page of results; we page through the rest.
use constant MAX_RESULTS_PER_PAGE => 1000;

# How long BigQuery may block before returning an incomplete response that we
# then have to poll for, and how many times we are willing to poll.
use constant QUERY_TIMEOUT_MS  => 60_000;
use constant MAX_POLL_ATTEMPTS => 30;

# Log levels
use constant DEBUG_OUTPUT => 1;

Bugzilla->usage_mode(USAGE_MODE_CMDLINE);

getopt
  'd|debug'   => \my $debug,
  'n|dry-run' => \my $dry_run,
  'q|quiet'   => \my $quiet,
  't|test'    => \my $test;

# Sanity checks
Bugzilla->params->{github_user_map_sync_enabled}
  || die "GitHub user map sync not enabled.\n";

my $base_url = Bugzilla->params->{github_user_map_base_url};
$base_url || die "Invalid BigQuery base URL.\n";
$base_url =~ s{/\z}{};

# The query job runs in (and is billed to) our own project, while the table
# lives in an SRE-managed project we can only read from, so the two are
# configured separately.
my $project_id = Bugzilla->params->{github_user_map_project_id};
$project_id || die "Invalid BigQuery project ID.\n";

my $table_project_id = Bugzilla->params->{github_user_map_table_project_id};
$table_project_id || die "Invalid BigQuery table project ID.\n";

my $dataset_id = Bugzilla->params->{github_user_map_dataset_id};
$dataset_id || die "Invalid BigQuery dataset ID.\n";

my $table_id = Bugzilla->params->{github_user_map_table_id};
$table_id || die "Invalid BigQuery table ID.\n";

my $ua = LWP::UserAgent::Determined->new(
  agent                 => 'Bugzilla',
  keep_alive            => 10,
  requests_redirectable => [qw(GET HEAD DELETE PUT)],
);
$ua->timing('1,2,4,8,16,32');
$ua->timeout(300);    # five minutes
if (my $proxy = Bugzilla->params->{proxy_url}) {
  $ua->proxy(['https', 'http'], $proxy);

  # The same $ua fetches our access token from the GKE metadata server, which
  # is link-local and unreachable through an outbound proxy.
  $ua->no_proxy('metadata.google.internal');
}

# The ORDER BY is not cosmetic: it makes both the paging below and the
# duplicate resolution further down independent of however BigQuery happens to
# return the rows this time.
my $sql = sprintf 'SELECT %s, %s, %s, %s FROM `%s.%s.%s` ORDER BY %s, %s, %s',
  GITHUB_USERNAME_COLUMN, BUGZILLA_EMAIL_COLUMN, EMAIL_COLUMN,
  MANAGER_EMAIL_COLUMN,   $table_project_id, $dataset_id, $table_id,
  GITHUB_USERNAME_COLUMN, BUGZILLA_EMAIL_COLUMN, EMAIL_COLUMN;

logger("Querying BigQuery: $sql");

my $bq_rows = run_query($sql);

logger('Retrieved ' . scalar(@{$bq_rows}) . ' rows from BigQuery.');

my $mappings = build_mappings($bq_rows);

# Refuse to wipe the table if the query came back empty. An empty result is
# far more likely to mean a broken query or a dataset outage than every
# mapping being deleted at once, and an empty table silently switches off
# pull request auto-assignment.
if (!keys %{$mappings}) {
  die "No usable mappings returned. Leaving github_user_map unchanged.\n";
}

my $stats = Bugzilla::Extension::BMO::GitHubUserMap->sync_mappings($mappings,
  {dry_run => $dry_run});

logger(
  sprintf '%s%d added, %d updated, %d removed, %d unchanged.',
  ($dry_run ? 'Dry run: ' : ''),
  $stats->{added},
  $stats->{updated},
  $stats->{removed},
  $stats->{unchanged}
);

# Turn the rows from BigQuery into the hashref that sync_mappings() expects,
# keyed by GitHub username.
#
# A mapping is only useful if both ends resolve, so rows naming a Bugzilla
# account we do not have are counted and skipped rather than treated as an
# error: the dataset covers more than one system and will always run ahead of
# or behind our profiles table.
sub build_mappings {
  my ($bq_rows) = @_;

  # Managers need not have linked a GitHub account, so look at every row.
  my %bugzilla_emails;
  foreach my $row (@{$bq_rows}) {
    my $email          = lc(trim($row->{+EMAIL_COLUMN}) // '');
    my $bugzilla_email = trim($row->{+BUGZILLA_EMAIL_COLUMN}) // '';
    $bugzilla_emails{$email} ||= $bugzilla_email if $email ne '';
  }

  my %mappings;
  my %manager_ids;
  my $unknown_users = 0;
  my $duplicates    = 0;
  my $invalid       = 0;

  foreach my $row (@{$bq_rows}) {
    # Trimmed because MySQL ignores trailing spaces when comparing, so a padded
    # copy of a username would violate the unique index and abort the sync.
    my $github_username = trim($row->{+GITHUB_USERNAME_COLUMN});
    my $bugzilla_email  = trim($row->{+BUGZILLA_EMAIL_COLUMN});

    next if !defined $github_username || $github_username eq '';
    next if !defined $bugzilla_email  || $bugzilla_email eq '';

    $github_username = lc $github_username;

    # Perl compares these keys byte for byte but the unique index compares by
    # collation, so "renee" and "renée" would be two mappings here and one row
    # there, aborting the sync.
    if ($github_username !~ GITHUB_LOGIN_RE) {
      $invalid++;
      logger("Invalid GitHub username for $bugzilla_email, skipping.");
      next;
    }

    my $user = Bugzilla::User->new({name => $bugzilla_email, cache => 1});
    if (!$user) {
      $unknown_users++;
      logger("No Bugzilla account for $bugzilla_email ($github_username), skipping.",
        DEBUG_OUTPUT);
      next;
    }

    my $manager_email = lc(trim($row->{+MANAGER_EMAIL_COLUMN}) // '') || undef;
    if ($manager_email && !exists $manager_ids{$manager_email}) {
      $manager_ids{$manager_email}
        = find_manager_id($manager_email, $bugzilla_emails{$manager_email});
    }
    my $mapping = {
      user_id         => $user->id,
      manager_email   => $manager_email,
      manager_user_id => $manager_email ? $manager_ids{$manager_email} : undef,
    };

    # The same GitHub account pointing at two different Bugzilla accounts is a
    # problem in the source data. Prefer an enabled account, since get_user()
    # never returns a disabled one. Otherwise keep the first, which the query's
    # ORDER BY makes the lowest bugzilla_email rather than whichever row arrived
    # first. Either way, make the conflict visible.
    if (exists $mappings{$github_username}
      && $mappings{$github_username}->{user_id} != $user->id)
    {
      $duplicates++;
      my $kept = Bugzilla::User->new(
        {id => $mappings{$github_username}->{user_id}, cache => 1});
      my $ignored = $user;
      if ($user->is_enabled && !$kept->is_enabled) {
        ($kept, $ignored) = ($user, $kept);
        $mappings{$github_username} = $mapping;
      }
      logger("Conflicting mapping for $github_username: keeping user id "
          . $kept->id
          . ', ignoring '
          . $ignored->id
          . '.');
      next;
    }

    $mappings{$github_username} = $mapping;

    logger("$github_username => " . $user->login, DEBUG_OUTPUT);
  }

  logger(
    'Mapped ' . scalar(keys %mappings) . ' GitHub accounts to Bugzilla users.');
  logger(
    sprintf 'Linked %d of %d managers to Bugzilla users.',
    scalar(grep {defined} values %manager_ids),
    scalar(keys %manager_ids)
  );
  logger("Skipped $unknown_users rows with no matching Bugzilla account.")
    if $unknown_users;
  logger("Ignored $duplicates conflicting rows.") if $duplicates;
  logger("Skipped $invalid rows with an invalid GitHub username.") if $invalid;

  return \%mappings;
}

# Return the id of a manager's enabled Bugzilla account, or undef. Most staff
# have not linked a Bugzilla account in the dataset, so fall back to their Duo
# username.
sub find_manager_id {
  my ($manager_email, $bugzilla_email) = @_;

  if ($bugzilla_email) {
    my $user = Bugzilla::User->new({name => $bugzilla_email, cache => 1});
    return $user->id if $user && $user->is_enabled;
  }

  my $user = Bugzilla::Extension::BMO::GitHubUserMap->get_user_by_ldap_email(
    $manager_email);
  return $user->id if $user;

  logger("No single Bugzilla account for manager $manager_email.", DEBUG_OUTPUT);
  return undef;
}

# Run $sql against BigQuery and return an arrayref of hashrefs keyed by column
# name. Results are paged, and a query that has not finished within
# QUERY_TIMEOUT_MS is polled until it has.
sub run_query {
  my ($sql) = @_;

  my $url     = Mojo::URL->new("$base_url/projects/$project_id/queries");
  my $request = HTTP::Request->new('POST', $url->to_string, _http_headers());
  $request->header('Content-Type' => 'application/json');
  $request->content(encode_json({
    query        => $sql,
    useLegacySql => false,
    maxResults   => MAX_RESULTS_PER_PAGE,
    timeoutMs    => QUERY_TIMEOUT_MS,
  }));

  my $result = _send($request);

  my $job_id   = $result->{jobReference}->{jobId};
  my $location = $result->{jobReference}->{location};

  # BigQuery returns as soon as timeoutMs elapses whether or not the query has
  # finished, so the first response may carry no rows at all.
  $result = _wait_for_job($result, $job_id, $location);

  my @fields = map { $_->{name} } @{$result->{schema}->{fields} || []};
  my @rows   = _extract_rows($result, \@fields);

  while (my $page_token = $result->{pageToken}) {
    logger('Fetching next page of results.', DEBUG_OUTPUT);
    $result = _get_query_results($job_id, $location, $page_token);

    # Every page can time out the same way the first request did, and an
    # incomplete response carries neither rows nor a page token. Stopping
    # there would look exactly like a complete result set, and sync_mappings()
    # deletes every mapping we fail to return.
    $result = _wait_for_job($result, $job_id, $location, $page_token);

    push @rows, _extract_rows($result, \@fields);
  }

  # Belt and braces: BigQuery reports the size of the whole result set on
  # every page, so refuse to act on a short read however it came about.
  my $total_rows = $result->{totalRows};
  if (defined $total_rows && @rows != $total_rows) {
    die sprintf "BigQuery job %s returned %d of %d rows.\n", $job_id,
      scalar(@rows), $total_rows;
  }

  return \@rows;
}

# Poll until BigQuery says the job has finished, returning the last response.
# Re-requesting a page token is safe: results are stable for the life of the
# job, so a retry returns the same page rather than advancing past it.
sub _wait_for_job {
  my ($result, $job_id, $location, $page_token) = @_;

  my $attempts = 0;
  while (!$result->{jobComplete}) {
    if (++$attempts > MAX_POLL_ATTEMPTS) {
      die "BigQuery job $job_id did not complete in time.\n";
    }
    logger("Job $job_id not complete, polling (attempt $attempts).", DEBUG_OUTPUT);
    $result = _get_query_results($job_id, $location, $page_token);
  }

  return $result;
}

sub _get_query_results {
  my ($job_id, $location, $page_token) = @_;

  my $url = Mojo::URL->new("$base_url/projects/$project_id/queries/$job_id");
  $url->query(maxResults => MAX_RESULTS_PER_PAGE, timeoutMs => QUERY_TIMEOUT_MS);
  $url->query({location  => $location})   if $location;
  $url->query({pageToken => $page_token}) if $page_token;

  return _send(HTTP::Request->new('GET', $url->to_string, _http_headers()));
}

# BigQuery returns rows positionally as {f => [{v => ...}, ...]}, so pair each
# value up with the column name from the result schema.
sub _extract_rows {
  my ($result, $fields) = @_;

  my @rows;
  foreach my $row (@{$result->{rows} || []}) {
    my %values;
    for my $i (0 .. $#{$fields}) {
      $values{$fields->[$i]} = $row->{f}->[$i]->{v};
    }
    push @rows, \%values;
  }

  return @rows;
}

sub _send {
  my ($request) = @_;

  logger($request->method . ' ' . $request->uri, DEBUG_OUTPUT);

  my $res = $ua->request($request);
  if (!$res->is_success) {
    die 'Google BigQuery query failure: ' . $res->content . "\n";
  }

  logger($res->content, DEBUG_OUTPUT);

  return decode_json($res->content);
}

sub _http_headers {
  my $http_headers = HTTP::Headers->new;

  # The BigQuery emulator used by the test suite has no notion of access
  # tokens, so skip authentication when --test says that is what we are
  # talking to. This is deliberately not inferred from the shape of the base
  # URL: an operator who misconfigures github_user_map_base_url should get an
  # authentication failure rather than silently unauthenticated requests.
  if (!$test) {
    $http_headers->header(Authorization => 'Bearer ' . _get_access_token());
  }

  return $http_headers;
}

sub _get_access_token {
  state $access_token;    # We should only need to get this once
  state $token_expiry;

  if ($access_token && time < $token_expiry) {
    logger('Previous access token found', DEBUG_OUTPUT);
    return $access_token;
  }

# Google Kubernetes allows for the use of Workload Identity. This allows
# us to link two service accounts together and give special access for applications
# running under Kubernetes. We use the special access to get an OAuth2 access_token
# that can then be used for accessing the the Google API such as BigQuery.
  my $service_account = Bugzilla->params->{github_user_map_service_account};
  $service_account || die "Invalid BigQuery service account.\n";

  my $url
    = sprintf
    'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/%s/token',
    $service_account;

  my $http_headers = HTTP::Headers->new;
  $http_headers->header('Metadata-Flavor' => 'Google');

  my $res = $ua->request(HTTP::Request->new('GET', $url, $http_headers));
  if (!$res->is_success) {
    die 'Google access token failure: ' . $res->content . "\n";
  }

  my $result = decode_json($res->decoded_content);
  $access_token = $result->{access_token};
  $token_expiry = time + $result->{expires_in};

  logger('New access token returned', DEBUG_OUTPUT);

  return $access_token;
}

sub logger {
  my ($message, $level) = @_;

  # Skip if -q or --quiet was specified
  return if $quiet;

  # Skip if --debug was not specified and this is a DEBUG level entry
  return if (defined $level && $level == DEBUG_OUTPUT && !$debug);

  print time() . ": $message\n";
}

1;
