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

use Bugzilla::Util qw(loopback_callback_url loopback_callback_origin);
use Test2::V0;

# post_bug.cgi redirects to enter_bug.cgi's creation_callback after filing a
# bug, so anything accepted here is a redirect target. Only loopback http URLs
# with an explicit port and a plain path may pass.

my @good = (
  'http://127.0.0.1:8765',
  'http://127.0.0.1:8765/',
  'http://127.0.0.1:8765/done',
  'http://localhost:1/bug-filed/cb_1.x~y',
  'http://[::1]:65535/done',
);
is(loopback_callback_url($_), $_, "accepts $_") for @good;

my @bad = (
  undef,
  '',
  ['http://127.0.0.1:8765/'],
  'https://127.0.0.1:8765/',
  'http://127.0.0.1/',
  'http://127.0.0.1:/',
  'http://127.0.0.1:0/',
  'http://127.0.0.1:080/',
  'http://127.0.0.1:65536/',
  'http://127.0.0.1:99999/done',
  'http://localhost/done',
  'http://evil.example:8765/',
  'http://127.0.0.1.evil.example:8765/',
  'http://localhost.evil.example:8765/',
  'http://127.0.0.1:8765@evil.example/',
  'http://evil.example@127.0.0.1:8765/',
  'http://127.0.0.1:8765\\@evil.example/',
  'http://127.0.0.1:8765\\evil.example',
  'http://127.0.0.1:8765/done?next=https://evil.example/',
  'http://127.0.0.1:8765/done#frag',
  'http://127.0.0.1:8765/done%2F%2Fevil.example',
  "http://127.0.0.1:8765/done\n",
  "http://127.0.0.1:8765/\nLocation: https://evil.example/",
  ' http://127.0.0.1:8765/',
  'HTTP://127.0.0.1:8765/',
  'http://0.0.0.0:8765/',
  'http://2130706433:8765/',
  'http://[::ffff:127.0.0.1]:8765/',
  '//127.0.0.1:8765/',
  'javascript:alert(1)//http://127.0.0.1:8765/',
);
foreach my $url (@bad) {
  my $name = defined $url ? (ref $url ? 'an array ref' : "'$url'") : 'undef';
  $name =~ s/\n/\\n/g;
  is(loopback_callback_url($url), undef, "rejects $name");
}

# The CSP form-action origin enter_bug.cgi allows for a callback.
is(loopback_callback_origin('http://127.0.0.1:8765/done'),
  'http://127.0.0.1:8765', 'origin of an IPv4 callback');
is(loopback_callback_origin('http://localhost:1'),
  'http://localhost:1', 'origin of a callback without a path');
is(loopback_callback_origin('http://[::1]:65535/a/b'),
  'http://[::1]:65535', 'origin of an IPv6 callback');
is(loopback_callback_origin($_), undef, "no origin for a rejected URL")
  for ('http://evil.example:8765/', 'http://127.0.0.1:99999/', undef);

done_testing;
