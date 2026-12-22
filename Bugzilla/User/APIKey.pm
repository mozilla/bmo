# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::User::APIKey;

use 5.10.1;
use strict;
use warnings;

use base qw(Bugzilla::Object);

use Bugzilla::User;
use Bugzilla::Util qw(generate_random_password trim);
use Bugzilla::Error;

use Digest::SHA     qw(hmac_sha256_hex sha256_hex);
use List::MoreUtils qw(any uniq);
use Mojo::JSON      qw(decode_json encode_json);

#####################################################################
# Overridden Constants that are used as methods
#####################################################################

use constant DB_TABLE   => 'user_api_keys';
use constant DB_COLUMNS => qw(
  id
  user_id
  api_key
  api_key_hash
  api_key_prefix
  webhook
  scopes
  app_id
  description
  revoked
  creation_ts
  last_used
  last_used_ip
  sticky
);

use constant UPDATE_COLUMNS => qw(description revoked last_used last_used_ip sticky);
use constant VALIDATORS     => {
  api_key     => \&_check_api_key,
  app_id      => \&_check_app_id,
  description => \&_check_description,
  revoked     => \&Bugzilla::Object::check_boolean,
  scopes      => \&_check_scopes,
  sticky      => \&Bugzilla::Object::check_boolean,
  webhook     => \&_check_webhook,
};
use constant LIST_ORDER => 'id';
use constant NAME_FIELD => 'api_key_prefix';

# What a key can be given access to. A request may only use a key that has
# the scope its route requires, or "*", which existing keys got and which
# gives access to everything. Write does not imply read.
use constant ALL_SCOPES => [
  {
    name        => 'bug.read',
    description =>
      'Read bugs and their history, and search their comments and attachments'
  },
  {name => 'bug.write', description => 'Create and change bugs'},
  {name => 'bug.alias', description => 'Change the alias of bugs, nothing else'},
  {name => 'comment.read',  description => 'Read comments'},
  {
    name        => 'comment.write',
    description =>
      'Add and edit comments, and change their tags, privacy and reactions'
  },
  {name => 'attachment.read',  description => 'Read attachments'},
  {name => 'attachment.write', description => 'Add and change attachments'},
  {name => 'user.read',        description => 'Read user accounts'},
  {
    name        => 'user.write',
    description =>
      'Create and change user accounts, including their passwords and groups'
  },
  {name => 'group.read',       description => 'Read groups'},
  {
    name        => 'group.write',
    description =>
      'Create and change groups, including who is in them through the user regexp'
  },
  {
    name        => 'product.read',
    description => 'Read products and their components'
  },
  {name => 'product.write',    description => 'Create products'},
  {name => 'component.read',   description => 'Read components'},
  {name => 'component.write',  description => 'Create and change components'},
  {name => 'classification.read', description => 'Read classifications'},
];

# Exclude these objects from memcached
use constant USE_MEMCACHED => 0;

# Accessors
sub id             { return $_[0]->{id} }
sub user_id        { return $_[0]->{user_id} }
sub api_key        { return $_[0]->{api_key} }
sub api_key_hash   { return $_[0]->{api_key_hash} }
sub api_key_prefix { return $_[0]->{api_key_prefix} }
sub webhook        { return $_[0]->{webhook} }
sub app_id         { return $_[0]->{app_id} }
sub description    { return $_[0]->{description} }
sub revoked        { return $_[0]->{revoked} }
sub creation_ts    { return $_[0]->{creation_ts} }
sub last_used      { return $_[0]->{last_used} }
sub last_used_ip   { return $_[0]->{last_used_ip} }
sub sticky         { return $_[0]->{sticky} }

# The column holds a JSON array.
sub scopes {
  my ($self) = @_;
  return $self->{_scopes} //= decode_json($self->{scopes});
}

sub has_scope {
  my ($self, $scope) = @_;
  return any { $_ eq '*' || $_ eq $scope } @{$self->scopes};
}

# Helpers
sub user {
  my $self = shift;
  $self->{user} //= Bugzilla::User->new({name => $self->user_id, cache => 1});
  return $self->{user};
}

sub update_last_used {
  my ($self, $remote_ip) = @_;
  my $timestamp = Bugzilla->dbh->selectrow_array('SELECT LOCALTIMESTAMP(0)');
  $self->set('last_used',    $timestamp);
  $self->set('last_used_ip', $remote_ip);
  $self->update;
}

# We override Object.pm audit_log cause we need to remove the
# last_used and last_used_ip changes so they are not logged.
# Otherwise the audit_log table would fill up from people just
# normally using the api keys.
sub audit_log {
  my ($self, $changes) = @_;

  # Only interested in AUDIT_UPDATE
  if (ref $changes eq 'HASH') {
    delete $changes->{last_used};
    delete $changes->{last_used_ip};
  }
  $self->SUPER::audit_log($changes);
}

# Setters
sub set_description { $_[0]->set('description', $_[1]); }
sub set_revoked     { $_[0]->set('revoked',     $_[1]); }
sub set_sticky      { $_[0]->set('sticky',      $_[1]); }

# Validators
sub run_create_validators {
  my ($class, $params) = @_;

  # A new key has no access unless given some. The column defaults to "*"
  # for the keys that pods on the previous code create during the deploy.
  $params = $class->SUPER::run_create_validators({scopes => [], %$params});
  $params->{creation_ts}
    ||= Bugzilla->dbh->selectrow_array('SELECT LOCALTIMESTAMP(0)');

  # A webhook key has no hash: no REST request can find it.
  unless ($params->{webhook}) {
    $params->{api_key_hash}   = sha256_hex($params->{api_key});
    $params->{api_key_prefix} = substr($params->{api_key}, 0, 8);
  }
  return $params;
}

# Only the hash of the key is stored: the key is returned once, by create.
# api_key gets another random value, which pods on the previous code can
# neither look up nor sign webhooks with during the rolling deploy: an empty
# value would let them accept webhooks signed with an empty key.
sub insert_create_data {
  my ($class, $field_values) = @_;
  my $text = $field_values->{api_key};
  $field_values->{api_key} = generate_random_password(40);
  my $key = $class->SUPER::insert_create_data($field_values);
  $key->{api_key} = $text;
  return $key;
}

# The key whose text is $text, looked up by its hash. A key created by a pod
# still on the code before bug 2092676 has no hash yet: it is looked up by its
# text and gets its hash on the way. Never a webhook key, which only signs
# webhooks.
# ponytail: the lookup by text goes away with the api_key column (step 3).
sub new_from_key {
  my ($class, $text) = @_;

  # sha256_hex dies on wide characters, which no key has.
  return undef if !defined $text || $text eq '' || $text =~ /[^[:ascii:]]/;
  my $dbh  = Bugzilla->dbh;
  my $hash = sha256_hex($text);

  my $id
    = $dbh->selectrow_array(
    'SELECT id FROM user_api_keys WHERE api_key_hash = ? AND webhook = 0',
    undef, $hash);
  return $class->new($id) if $id;

  $id = $dbh->selectrow_array(
    'SELECT id FROM user_api_keys
      WHERE api_key_hash IS NULL AND api_key = ? AND webhook = 0', undef, $text
  );
  my $key = $id && $class->new($id);

  # MySQL compares the text case-insensitively.
  return undef if !$key || $key->api_key ne $text;
  $dbh->do(
    'UPDATE user_api_keys SET api_key_hash = ?, api_key_prefix = ? WHERE id = ?',
    undef, $hash, substr($text, 0, 8), $id);
  $key->{api_key_hash}   = $hash;
  $key->{api_key_prefix} = substr($text, 0, 8);
  return $key;
}

# The secret a webhook key signs GitHub webhooks with. It is derived, not
# stored: signing a webhook takes both the database and localconfig.
sub webhook_secret {
  my ($self) = @_;
  return undef unless $self->webhook;
  return $self->derive_webhook_secret($self->id);
}

sub derive_webhook_secret {
  my ($class, $id) = @_;
  return hmac_sha256_hex("github-webhook:$id", _webhook_key_secret());
}

# With no secret, anyone who knows a key's id could sign as it.
sub _webhook_key_secret {
  return Bugzilla->localconfig->webhook_key_secret
    || ThrowCodeError('webhook_key_secret_unset');
}

sub _check_api_key     { return generate_random_password(40); }
sub _check_description { return trim($_[1]) || ''; }

sub _check_scopes {
  my ($invocant, $scopes) = @_;
  state $valid = {'*' => 1, map { $_->{name} => 1 } @{ALL_SCOPES()}};
  $scopes //= [];
  foreach my $scope (@$scopes) {
    ThrowUserError('api_key_scope_invalid', {scope => $scope})
      unless defined $scope && $valid->{$scope};
  }

  # Full access already gives every scope.
  return encode_json(['*']) if any { $_ eq '*' } @$scopes;
  return encode_json([uniq @$scopes]);
}

# A webhook key whose secret cannot be derived would be useless.
sub _check_webhook {
  my ($invocant, $value) = @_;
  $value = Bugzilla::Object::check_boolean($invocant, $value);
  _webhook_key_secret() if $value;
  return $value;
}

sub _check_app_id {
  my ($invocant, $app_id) = @_;

  ThrowCodeError("invalid_app_id", {app_id => $app_id})
    unless $app_id =~ /^[[:xdigit:]]+$/;

  return $app_id;
}

sub create_special {
  my ($class, @args) = @_;
  local VALIDATORS->{api_key} = sub { return $_[1] };
  return $class->create(@args);
}
1;

__END__

=head1 NAME

Bugzilla::User::APIKey - Model for an api key belonging to a user.

=head1 SYNOPSIS

  use Bugzilla::User::APIKey;

  my $api_key = Bugzilla::User::APIKey->new($id);
  my $api_key = Bugzilla::User::APIKey->new_from_key($api_key_text);

  # Class Functions
  $user_api_key = Bugzilla::User::APIKey->create({
      description => $description,
  });

=head1 DESCRIPTION

This package handles Bugzilla User::APIKey.

C<Bugzilla::User::APIKey> is an implementation of L<Bugzilla::Object>, and
thus provides all the methods of L<Bugzilla::Object> in addition to the methods
listed below.

=head1 METHODS

=head2 Class Methods

=over

=item C<new_from_key($text)>

Returns the API key whose text is C<$text>, or C<undef>. Looks it up by its
hash; a key without a hash yet, created by the code before bug 2092676, is
looked up by its text and gets its hash. Never returns a webhook key.

=item C<ALL_SCOPES>

The scopes a key can have, an array reference of hashes with a C<name> and a
C<description>.

=item C<derive_webhook_secret($id)>

The secret of the webhook key whose id is C<$id>.

=back

=head2 Accessor Methods

=over

=item C<id>

The internal id of the api key.

=item C<user>

The Bugzilla::User object that this api key belongs to.

=item C<user_id>

The user id that this api key belongs to.

=item C<api_key>

The API key, which is a random string. Only the object returned by C<create>
has it: the key itself is not stored, the C<api_key> column holds another
random value.

=item C<api_key_hash>

The SHA-256 hash of the API key, in hex, which API requests look the key up by.
C<undef> for a webhook key.

=item C<api_key_prefix>

The first 8 characters of the API key, to tell keys apart. C<undef> for a
webhook key.

=item C<webhook>

If true, the key is a GitHub webhook key: a member of the
C<github-webhook-bot> group signs GitHub webhooks with its C<webhook_secret>.
Set when the key is created, and cannot be changed.

=item C<webhook_secret>

The secret of a webhook key, C<undef> for other keys. It is not stored but
derived from the key's id and the C<webhook_key_secret> of localconfig.

=item C<scopes>

The scopes of the key, an array reference of names from C<ALL_SCOPES>, or
C<*> for access to everything. A key created with no C<scopes> has none.

=item C<has_scope($scope)>

True if the key has C<$scope> or C<*>.

=item C<description>

An optional string that lets the user describe what a key is used for.
For example: "Dashboard key", "Application X key".

=item C<revoked>

If true, this api key cannot be used.

=item C<last_used>

The date that this key was last used. undef if never used.

=item C<update_last_used>

Updates the last used value to the current timestamp. This is updated even
if the RPC call resulted in an error. It is not updated when the description
or the revoked flag is changed.

=item C<set_description>

Sets the new description

=item C<set_revoked>

Sets the revoked flag

=back
