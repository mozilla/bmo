# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Hackbot::Constants;

use 5.10.1;
use strict;
use warnings;

use base 'Exporter';

our @EXPORT = qw(
  HACKBOT_GROUP
  HACKBOT_API_TIMEOUT
  HACKBOT_MAX_RUNS
  HACKBOT_CACHE_SECONDS
  HACKBOT_REVALIDATE_SECONDS
  HACKBOT_ERROR_CACHE_SECONDS
  HACKBOT_RUN_STATUSES
  HACKBOT_RUN_ID_REGEX
  HACKBOT_FEEDBACK_RATINGS
  HACKBOT_FEEDBACK_MAX_TEXT
  HACKBOT_FEEDBACK_CLOSED_FOR
  HACKBOT_FEEDBACK_RATE_LIMIT
);

# How much feedback one user may send, as [count, seconds]. Each submission is a
# call to Hackbot, so this always applies; a hackbot_feedback entry in the
# rate_limit_rules param replaces it.
use constant HACKBOT_FEEDBACK_RATE_LIMIT => [30, 60];

# The ratings a reader can give a Hackbot comment.
use constant HACKBOT_FEEDBACK_RATINGS =>
  {map { $_ => 1 } qw(helpful not_helpful)};

# The longest free-text feedback accepted, in characters.
use constant HACKBOT_FEEDBACK_MAX_TEXT => 2000;

# Like comment reactions, a bug closed this long ago no longer takes feedback.
use constant HACKBOT_FEEDBACK_CLOSED_FOR => {months => 3};

# Only members of this group see Hackbot runs, on the bug page or via the API.
use constant HACKBOT_GROUP => 'editbugs';

# Seconds to wait for the Hackbot API before giving up. The table is loaded
# asynchronously, so a slow API delays only the table, never the bug page.
use constant HACKBOT_API_TIMEOUT => 10;

# The most runs shown for one bug. The API returns them all, newest first, and
# BugRuns keeps this many.
use constant HACKBOT_MAX_RUNS => 50;

# Freshness window: how long a cached run list is served without contacting
# Hackbot. Kept short because a run moves pending -> running -> done within
# minutes, and the point of the table is to show that progress.
use constant HACKBOT_CACHE_SECONDS => 30;

# Hard memcached TTL. Much longer than the freshness window so the stored ETag
# outlives it and a stale entry can be revalidated with If-None-Match (a cheap
# 304) instead of a full fetch.
use constant HACKBOT_REVALIDATE_SECONDS => 86_400;

# How long to wait after a failed lookup before asking Hackbot again, so an
# outage doesn't add an API call to every bug view, while still recovering
# quickly. Meanwhile the last good run list is served if there is one, or
# else the failure itself is cached.
use constant HACKBOT_ERROR_CACHE_SECONDS => 60;

# The run states defined by the Hackbot API (RunStatus in hackbot-api).
use constant HACKBOT_RUN_STATUSES =>
  {map { $_ => 1 } qw(pending running succeeded failed timed_out)};

# Run ids are UUIDs. Anything else is dropped rather than put into a link.
use constant HACKBOT_RUN_ID_REGEX => qr{
  ^ [[:xdigit:]]{8} - [[:xdigit:]]{4} - [[:xdigit:]]{4}
    - [[:xdigit:]]{4} - [[:xdigit:]]{12} $
}x;

1;
