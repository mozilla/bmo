# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::Extension::Hackbot::Config;

use 5.10.1;
use strict;
use warnings;

use Bugzilla::Config::Common;
use Bugzilla::User;

use JSON::MaybeXS ();

our $sortkey = 1310;

# The categories offered with a "Not helpful" rating, by agent. They are the
# ai-triage-* comment tags frontend-triage used to ask for, without the prefix.
use constant DEFAULT_FEEDBACK_CATEGORIES => <<'END';
{
  "frontend-triage": [
    {"id": "wrong-file", "label": "Wrong file"},
    {"id": "wrong-cause", "label": "Wrong root cause"},
    {"id": "hallucination", "label": "Made something up"},
    {"id": "out-of-scope", "label": "Out of scope"},
    {"id": "not-a-bug", "label": "Not a bug"},
    {"id": "wrong-fix", "label": "Fix wouldn't work"},
    {"id": "shallow-fix", "label": "Only treats the symptom"},
    {"id": "wrong-severity", "label": "Wrong severity"}
  ]
}
END

sub get_param_list {
  return (
    {
      name    => 'hackbot_user',
      type    => 't',
      default => '',
      checker => \&check_hackbot_user,
    },
    {name => 'hackbot_runs_enabled', type => 'b', default => 0},
    {
      name    => 'hackbot_api_url',
      type    => 't',
      default => 'https://hackbot-api.moz.tools/',
      checker => \&check_urlbase
    },
    {name => 'hackbot_api_key', type => 'p', default => ''},
    {
      name    => 'hackbot_ui_url',
      type    => 't',
      default => 'https://hackbot.moz.tools/',
      checker => \&check_urlbase
    },
    {name => 'hackbot_feedback_enabled', type => 'b', default => 0},
    {
      name    => 'hackbot_feedback_categories',
      type    => 'l',
      default => DEFAULT_FEEDBACK_CATEGORIES,
      checker => \&check_feedback_categories,
    },
  );
}

sub check_feedback_categories {
  my ($value) = @_;
  my $config = eval { JSON::MaybeXS->new->decode($value) };
  return 'The value is not valid JSON.' unless defined $config;
  return 'The value must be a JSON object with an agent name for each key.'
    unless ref $config eq 'HASH';

  foreach my $agent (sort keys %$config) {
    my $categories = $config->{$agent};
    return "The categories for '$agent' must be a list."
      unless ref $categories eq 'ARRAY';

    my %seen;
    foreach my $category (@$categories) {
      return "Each category for '$agent' needs an id and a label."
        if ref $category ne 'HASH'
        || !defined $category->{id}
        || ref $category->{id}
        || !defined $category->{label}
        || ref $category->{label}
        || $category->{label} !~ /\S/;
      return "The category id '$category->{id}' for '$agent' may only use"
        . ' lowercase letters, digits and hyphens.'
        if $category->{id} !~ /\A[[:lower:][:digit:]-]{1,32}\z/a;
      return "The category id '$category->{id}' appears twice for '$agent'."
        if $seen{$category->{id}}++;
    }
  }

  return '';
}

# Empty is valid: it turns the comment metadata integration off.
sub check_hackbot_user {
  my ($login) = @_;
  return '' if $login eq '' || Bugzilla::User::login_to_id($login);
  return "There is no user named '$login'.";
}

1;
