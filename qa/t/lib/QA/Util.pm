# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

# -*- Mode: perl; indent-tabs-mode: nil -*-

package QA::Util;

use strict;
use Data::Dumper;
use Test::More;
use Test::WWW::Selenium;
use Digest::SHA qw(hmac_sha256_hex);
use Mojo::JSON qw(encode_json); 
use MIME::Base64 qw(decode_base64);
use Sys::Hostname qw(hostname);
use Socket qw(inet_ntoa);
use Bugzilla::RNG;
use Bugzilla::Test::Selenium;
use Selenium::Firefox::Profile;
use URI;
use URI::Escape;
use URI::QueryParam;

# Fixes wide character warnings
BEGIN {
  my $builder = Test::More->builder;
  binmode $builder->output,         ":encoding(utf8)";
  binmode $builder->failure_output, ":encoding(utf8)";
  binmode $builder->todo_output,    ":encoding(utf8)";
}

use base qw(Exporter);
@QA::Util::EXPORT = qw(
  trim
  url_quote
  random_string
  generate_payload_signature
  github_webhook_secret

  log_in
  logout
  file_bug_in_product
  create_bug
  edit_bug
  edit_bug_and_return
  get_config
  go_to_bug
  expand_all_modules
  go_to_home
  go_to_admin
  edit_product
  add_product
  open_advanced_search_page
  set_parameters
  screenshot_page

  get_selenium
  check_page_load
  wait_for_js

  WAIT_TIME
  CHROME_MODE
);

# How long we wait for pages to load.
use constant WAIT_TIME => 60000;
use constant CONF_FILE => $ENV{BZ_QA_CONF_FILE}
  // "../config/selenium_test.conf";
use constant CHROME_MODE => 1;

#####################
# Utility Functions #
#####################

sub random_string {
  my $size = shift || 30;    # default to 30 chars if nothing specified
  return
    join("", map { ('0' .. '9', 'a' .. 'z', 'A' .. 'Z')[Bugzilla::RNG::rand 62] } (1 .. $size));
}

# Remove consecutive as well as leading and trailing whitespaces.
sub trim {
  my ($str) = @_;
  if ($str) {
    $str =~ s/[\r\n\t\s]+/ /g;
    $str =~ s/^\s+//g;
    $str =~ s/\s+$//g;
  }
  return $str;
}

# This originally came from CGI.pm, by Lincoln D. Stein
sub url_quote {
  my ($toencode) = (@_);
  $toencode =~ s/([^a-zA-Z0-9_\-.])/uc sprintf("%%%02x",ord($1))/eg;
  return $toencode;
}

# https://docs.github.com/en/developers/webhooks-and-events/webhooks/securing-your-webhooks
sub generate_payload_signature {
  return 'sha256=' . hmac_sha256_hex(encode_json($_[1]), $_[0]);
}

# The webhook secret of the github-automation account's webhook key.
sub github_webhook_secret {
  require Bugzilla::User;
  require Bugzilla::User::APIKey;
  my $user = Bugzilla::User->check(
    {name => get_config()->{github_automation_user_login}});
  my ($key) = @{Bugzilla::User::APIKey->match(
      {user_id => $user->id, webhook => 1, revoked => 0}
    )
  };
  die
    "no webhook key for the GitHub automation user: is BMO_webhook_key_secret set?\n"
    unless $key;
  return $key->webhook_secret;
}

###################
# Setup Functions #
###################

sub get_config {

  # read the test configuration file
  my $conf_file = CONF_FILE;
  my $config    = do($conf_file)
    or die "can't read configuration '$conf_file': $!$@";
  my $uri = URI->new($config->{browser_url});
  if (my $ip_packed = gethostbyname($uri->host)) {
    my $ip = inet_ntoa($ip_packed);
    $uri->host($ip);
    $config->{browser_ip_url} = "$uri";
  }
  else {
    die "unable to find IP for $config->{browser_url}\n";
  }
  return $config;
}

sub get_selenium {
  my $chrome_mode = shift;
  my $config      = get_config();
 
  my $sel = Bugzilla::Test::Selenium->new({
    driver_args => {
      browser_name => 'firefox',
      base_url     => $ENV{BZ_BASE_URL} || $config->{browser_url},
      javascript   => 1,
      extra_capabilities => {
        'moz:firefoxOptions' => {
          'args' => ['-headless'],
        }
      }
    }
  });

  $sel->driver->set_timeout('implicit',  600);
  $sel->driver->set_timeout('page load', 60000);

  return ($sel, $config);
}


################################
# Helpers for Selenium Scripts #
################################

sub go_to_home {
  my ($sel) = @_;
  $sel->open_ok("/home", undef, "Go to the home page");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_is("Bugzilla Main Page");
}

sub screenshot_page {
  my ($sel, $filename) = @_;
  open my $fh, '>:raw', $filename or die "unable to write $filename: $!";
  binmode $fh;
  print $fh decode_base64($sel->driver->screenshot());
  close $fh;
}

# Go to the home/login page and log in.
sub log_in {
  my ($sel, $config, $user) = @_;

  $sel->open_ok("/login", undef, "Go to the home page");
  $sel->title_is("Log in to Bugzilla");
  $sel->type_ok(
    "Bugzilla_login",
    $config->{"${user}_user_login"},
    "Enter $user login name"
  );
  $sel->type_ok(
    "Bugzilla_password",
    $config->{"${user}_user_passwd"},
    "Enter $user password"
  );
  $sel->click_ok("log_in", undef, "Submit credentials");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_is("Bugzilla Main Page", "User is logged in");
}

# Log out. Will fail if you are not logged in.
sub logout {
  my $sel = shift;
  $sel->open_ok('/logout', undef, "Logout");
  $sel->wait_for_page_to_load_ok(WAIT_TIME);
  $sel->title_is("Logged Out");
}

# Display the bug form to enter a bug in the given product.
sub file_bug_in_product {
  my ($sel, $product, $classification) = @_;
  my $config = get_config();

  # Set a local storage item that controls the visibility of UI elements
  $sel->driver->execute_script('localStorage.setItem("TUI", "{\"expert_fields\":1,\"history_query\"'
    . ':1,\"people_query\":1,\"information_query\":1,\"custom_search_query\":1}");');
  # Set a legacy cookie as well for backward compatibility
  $sel->add_cookie('TUI',
    'expert_fields=1&history_query=1&people_query=1&information_query=1&custom_search_query=1'
  );

  $classification ||= "Unclassified";
  $sel->click_ok("//a[./span[contains(text(), 'New Bug')]]", undef, "Go create a new bug");
  $sel->wait_for_page_to_load(WAIT_TIME);

  # Use normal bug form instead of helper
  if ($sel->is_text_present('Switch to the standard bug entry form')) {
    $sel->click_ok('//a[@id="advanced_link"]', undef, 'Switch to the standard bug entry form');
  }

  my $title = $sel->get_title();
  if ($sel->is_text_present("Select Classification")) {
    ok(1,
      "More than one enterable classification available. Display them in a list");
    $sel->click_ok("link=$classification", undef, "Choose $classification");
    $sel->wait_for_page_to_load(WAIT_TIME);
    $title = $sel->get_title();
  }
  if ($sel->is_text_present("Which product is affected by the problem")) {
    ok(1, "Which product is affected by the problem");
    $sel->click_ok('//a/span[contains(text(),"Other Products")]', undef, "Choose full product list");
    $sel->wait_for_page_to_load(WAIT_TIME);
    $title = $sel->get_title();
  }
  if ($sel->is_text_present($product)) {
    ok(1, "Display the list of enterable products");
    $sel->open_ok("/enter_bug.cgi?product=$product&format=__default__",
      undef,
      "Choose product $product"
    );
    $sel->wait_for_page_to_load(WAIT_TIME);
  }
  else {
    ok(1,
      "Only one product available in $classification. Skipping the 'Choose product' page."
    );
  }
  $sel->title_is("Enter Bug: $product", "Display form to enter bug data");

  # Select the defect type by default
  # `check_ok()` doesn't work here because the checkbox is invisible
  $sel->driver->execute_script('
    document.querySelector(\'input[name="bug_type"][value="defect"]\').checked = true;
  ');
}

sub create_bug {
  my ($sel, $bug_summary) = @_;
  $sel->click_ok('commit');
  $sel->wait_for_page_to_load_ok(WAIT_TIME);
  my $bug_id = $sel->find_element('//input[@name="id" and @type="hidden"]')->get_value();
  $sel->title_like(
    qr/$bug_id -( \(.*\))? $bug_summary/,
    "Bug $bug_id created with summary '$bug_summary'"
  );
  return $bug_id;
}

sub edit_bug {
  my ($sel, $bug_id, $bug_summary, $options) = @_;
  my $btn_id = $options ? $options->{id} : 'bottom-save-btn';
  remember_page($sel);
  $sel->click_ok($btn_id);
  $sel->wait_for_page_to_load_ok(WAIT_TIME);
  # Saving may try an API request first, so the new page can load after the click
  wait_for_new_page($sel);
  $sel->is_text_present_ok("Changes submitted for bug $bug_id");
}

sub edit_bug_and_return {
  my ($sel, $bug_id, $bug_summary, $options) = @_;
  edit_bug($sel, $bug_id, $bug_summary, $options);
  go_to_bug($sel, $bug_id);
}

# Go to show_bug.cgi.
sub go_to_bug {
  my ($sel, $bug_id, $no_edit) = @_;

  $sel->type_ok("quicksearch_top", $bug_id);
  remember_page($sel);
  $sel->driver->find_element('//*[@id="quicksearch_top"]')->submit;
  $sel->wait_for_page_to_load_ok(WAIT_TIME);
  check_page_load($sel,
    qq{http://HOSTNAME/show_bug.cgi?id=$bug_id});
  my $bug_title = $sel->get_title();
  utf8::encode($bug_title) if utf8::is_utf8($bug_title);
  $sel->title_like(qr/^$bug_id /, $bug_title);
  # The page is ready once the Edit button has its click handler. There is no
  # button when logged out.
  wait_for_js($sel, '
    const button = document.querySelector("#mode-btn");
    return !button || !!jQuery._data(button, "events")?.click;
  ') or ok(0, 'Bug page is ready within 5s');
  if (!$no_edit) {
    $sel->click_ok('mode-btn-readonly', 'Click Edit Bug');
    # The button is hidden once the editable field values have been loaded.
    wait_for_js($sel, 'return !document.querySelector("#mode-btn")?.offsetParent')
      or ok(0, 'Editable field values are loaded within 5s');
  }
  expand_all_modules($sel);

  # Remove the blue New Changes link because the sticky banner causes a click interception issue in
  # Selenium that cannot be reproduced in real browser environments
  $sel->driver->execute_script('document.querySelector(\'.new-changes-link\')?.remove();');
}

# Expand all bug modal panels via the action menu and wait for the slide
# animation to finish.
sub expand_all_modules {
  my ($sel) = @_;

  $sel->click_ok('action-menu-btn',   'Expand action menu');
  $sel->click_ok('action-expand-all', 'Expand all modal panels');

  # Expanding uses a jQuery slide animation that sets overflow:hidden on the
  # module content until it finishes. WebDriver treats the clipped fields as
  # not displayed (get_text returns ''), so wait for the animation to end.
  my $animating;
  for (0 .. 50) {
    $animating = $sel->driver->execute_script(
      'return window.jQuery ? jQuery(":animated").length : 0');
    last unless $animating;
    select(undef, undef, undef, 0.1) if $_ < 50;
  }
  if ($animating) {
    ok(0, 'Module expand animation finished within 5s');
    diag("$animating element(s) still animating; later get_text calls may return ''");
  }
}

# Poll a script returning a true value for up to 5 seconds, for page content
# that is updated asynchronously. Returns the script's last result.
sub wait_for_js {
  my ($sel, $script) = @_;
  my $result;
  for (0 .. 50) {
    $result = $sel->driver->execute_script($script);
    last if $result;
    select(undef, undef, undef, 0.1);
  }
  return $result;
}

# Go to admin.cgi.
sub go_to_admin {
  my $sel = shift;

  $sel->open_ok("/admin.cgi", undef, "Go to the Admin page");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_like(qr/^Administer your installation/, "Display admin.cgi");
}

# Go to editproducts.cgi and display the given product.
sub edit_product {
  my ($sel, $product, $classification) = @_;

  $classification ||= "Unclassified";
  go_to_admin($sel);
  $sel->click_ok("link=Products", undef, "Go to the Products page");
  $sel->wait_for_page_to_load(WAIT_TIME);
  my $title = $sel->get_title();
  if ($title eq "Select Classification") {
    ok(1,
      "More than one enterable classification available. Display them in a list");
    $sel->click_ok("link=$classification", undef, "Choose $classification");
    $sel->wait_for_page_to_load(WAIT_TIME);
  }
  else {
    $sel->title_is("Select product", "Display the list of enterable products");
  }
  $sel->click_ok("link=$product", undef, "Choose $product");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_is("Edit Product '$product'", "Display properties of $product");
}

sub add_product {
  my ($sel, $classification) = @_;

  $classification ||= "Unclassified";
  go_to_admin($sel);
  $sel->click_ok("link=Products", undef, "Go to the Products page");
  $sel->wait_for_page_to_load(WAIT_TIME);
  my $title = $sel->get_title();
  if ($title eq "Select Classification") {
    ok(1,
      "More than one enterable classification available. Display them in a list");
    $sel->click_ok(
      "//a[contains(\@href, '/editproducts.cgi?action=add&classification=$classification')]",
      undef,
      "Add product to $classification"
    );
  }
  else {
    $sel->title_is("Select product", "Display the list of enterable products");
    $sel->click_ok("link=Add", undef, "Add a new product");
  }
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_is("Add Product", "Display the new product form");
}

sub open_advanced_search_page {
  my $sel = shift;

  # Set a local storage item that controls the visibility of UI elements
  $sel->driver->execute_script('localStorage.setItem("TUI", "{\"expert_fields\":1,\"history_query\"'
    . ':1,\"people_query\":1,\"information_query\":1,\"custom_search_query\":1}");');
  # Set a legacy cookie as well for backward compatibility
  $sel->add_cookie('TUI',
    'expert_fields=1&history_query=1&people_query=1&information_query=1&custom_search_query=1'
  );

  $sel->click_ok("//a[./span[contains(text(), 'Advanced Search')]]");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->remove_all_selections('classification');
}

# $params is a hashref of the form:
# {section1 => { param1 => {type => '(text|select)', value => 'foo'},
#                param2 => {type => '(text|select)', value => 'bar'},
#                param3 => undef },
#  section2 => { param4 => ...},
# }
# section1, section2, ... is the name of the section
# param1, param2, ... is the name of the parameter (which must belong to the given section)
# type => 'text' is for text fields
# type => 'select' is for drop-down select fields
# undef is for radio buttons (in which case the parameter must be the ID of the radio button)
# value => 'foo' is the value of the parameter (either text or label)
sub set_parameters {
  my ($sel, $params) = @_;

  go_to_admin($sel);
  $sel->click_ok("link=Parameters", undef, "Go to the Config Parameters page");
  $sel->wait_for_page_to_load(WAIT_TIME);
  $sel->title_is("Parameters: General");
  my $last_section = "General";

  foreach my $section (keys %$params) {
    if ($section ne $last_section) {
      $sel->click_ok("link=$section");
      $sel->wait_for_page_to_load_ok(WAIT_TIME);
      $sel->title_is("Parameters: $section");
      $last_section = $section;
    }
    my $param_list = $params->{$section};
    foreach my $param (keys %$param_list) {
      my $data = $param_list->{$param};
      if (defined $data) {
        my $type  = $data->{type};
        my $value = $data->{value};

        if ($type eq 'text') {
          $sel->type_ok($param, $value);
        }
        elsif ($type eq 'select') {
          $sel->select_ok($param, "label=$value");
        }
        else {
          ok(0, "Unknown parameter type: $type");
        }
      }
      else {
        # If the value is undefined, then the param name is
        # the ID of the radio button.
        $sel->click_ok($param);
      }
    }
    $sel->click_ok('//input[@type="submit" and @value="Save Changes"]',
      undef, "Save Changes");
    $sel->wait_for_page_to_load_ok(WAIT_TIME);
    $sel->title_is("Parameters Updated");
  }
}

my @ANY_KEYS = qw( t token list_id );

# WebDriver gives each document's root element its own ID, so comparing IDs tells
# a newly loaded page from the previous one even when both have the same URL.
# Returns '' if there is no page or, with $loaded_only, if it is still loading.
sub current_page_id {
  my ($sel, $loaded_only) = @_;
  my $root = eval {
    $sel->driver->execute_script(
      'return !arguments[0] || document.readyState === "complete" ? document.documentElement : null',
      $loaded_only ? 1 : 0
    );
  };
  return $root ? $root->id : '';
}

my $last_page_id = '';

# Record the current page as the one that wait_for_new_page() must leave.
sub remember_page {
  my ($sel) = @_;
  $last_page_id = current_page_id($sel);
}

# Wait up to 10 seconds for a page other than the last remembered one to finish
# loading and, if given, for the $is_expected callback to return true. A timeout
# fails the test, because later checks could otherwise pass on the old page.
sub wait_for_new_page {
  my ($sel, $is_expected) = @_;
  for (0 .. 100) {
    my $page_id = current_page_id($sel, 1);
    return
      if $page_id
      && $page_id ne $last_page_id
      && (!$is_expected || $is_expected->());
    select(undef, undef, undef, 0.1);
  }
  ok(0, 'New page loaded within 10s');
  diag('Still at ' . $sel->get_location);
}

# Wait for a new page to load at the expected URL, then test the URL.
sub check_page_load {
  my ($sel, $expected) = @_;
  wait_for_new_page($sel, sub {
    my ($uri, $expected_uri) = comparable_uris($sel->get_location, $expected);
    return $uri eq $expected_uri;
  });
  my ($uri, $expected_uri) = comparable_uris($sel->get_location, $expected);
  remember_page($sel);

  my ($pkg, $file, $line) = caller;
  is($uri, $expected_uri, "checking location on $file line $line");
}

# Normalize the parts of two URLs that are allowed to differ.
sub comparable_uris {
  my ($uri, $expected_uri) = map { URI->new($_) } @_;

  foreach my $u ($expected_uri, $uri) {
    $u->host('HOSTNAME:8000') if $u->can('host');    # about:blank has no host
    # Remove list id from newquery param
    if ($u->query_param('newquery')) {
      my $newquery = $u->query_param('newquery');
      $newquery =~ s/list_id=[^&]+//g;
      $u->query_param(newquery => $newquery);
    }
    foreach my $any_key (@ANY_KEYS) {
      if ($u->query_param($any_key)) {
        $u->query_param($any_key => '__ANYTHING__');
      }
    }
  }

  if ($expected_uri->query_param('id') and $expected_uri->query_param('id') eq '__BUG_ID__') {
    $uri->query_param('id' => '__BUG_ID__');
  }

  if ($expected_uri->query_param('list_id') and $expected_uri->query_param('list_id') eq '__LIST_ID__') {
    $uri->query_param('list_id' => '__LIST_ID__');
  }

  # When comparing two URIs, we need the query params to be in the same order
  # otherwise the comparison fails even when the params are the same.
  fix_query_order($uri);
  fix_query_order($expected_uri);

  return ($uri, $expected_uri);
}

sub fix_query_order {
  my ($uri) = @_;
  my $query_hash = $uri->query_form_hash();
  my @out        = ();
  for my $key (sort keys %{$query_hash}) {
    if (ref $query_hash->{$key}) {
      for my $value (@{$query_hash->{$key}}) {
        push @out, sprintf("%s=%s", uri_escape_utf8($key), uri_escape_utf8($value));
      }
    }
    else {
      push @out,
        sprintf("%s=%s", uri_escape_utf8($key), uri_escape_utf8($query_hash->{$key}));
    }
  }
  my $query_string = join '&', @out;
  $uri->query($query_string);
}

1;

__END__
