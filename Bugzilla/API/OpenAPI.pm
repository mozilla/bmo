# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# This Source Code Form is "Incompatible With Secondary Licenses", as
# defined by the Mozilla Public License, v. 2.0.

package Bugzilla::API::OpenAPI;

use 5.10.1;
use strict;
use warnings;

use Bugzilla;
use Bugzilla::Constants;

use List::Util qw(any);
use Mojo::File ();
use Mojo::Util qw(class_to_path);
use YAML::XS   ();

use base qw(Exporter);
our @EXPORT_OK
  = qw(build_spec coverage match_operation openapi_path rest_operations);

# Only routes under this prefix are part of the REST API. The spec's server
# URL ends in it, so the paths in the spec and in the fragments are relative
# to it (/component, not /rest/component).
use constant REST_PREFIX => '/rest';

# A controller documents its routes in a YAML file next to its .pm file:
# Bugzilla/API/V1/Component.pm -> Bugzilla/API/V1/Component.openapi.yaml
use constant FRAGMENT_SUFFIX => '.openapi.yaml';

# The only top-level keys a fragment may contribute to the spec.
use constant FRAGMENT_KEYS => qw(components paths tags);

# A path item extension listing the path parameters that may span several
# segments (contain a /), because their route uses a Mojo wildcard
# placeholder (*name). An OpenAPI {name} cannot express this by itself.
use constant MULTI_SEGMENT_KEY => 'x-multi-segment-parameters';

# The methods that become operations. OPTIONS routes are CORS preflights and
# HEAD is implied by GET, so neither is documented.
use constant HTTP_METHODS => qw(delete get patch post put);

sub _base_file {
  return bz_locations()->{libpath} . '/Bugzilla/API/openapi.yaml';
}

# The complete OpenAPI document for the REST routes registered on $app.
# Only operations that both have a route and are described in a fragment are
# included, so the spec never advertises an endpoint that does not exist.
sub build_spec {
  my ($app) = @_;

  my $spec = _load_yaml(_base_file());
  $spec->{info}{version} = BUGZILLA_VERSION;
  $spec->{servers}
    = [{url => Bugzilla->localconfig->urlbase . substr(REST_PREFIX, 1)}];

  my @operations = rest_operations($app->routes);
  my %routed     = map { _op_key($_->{method}, $_->{path}) => 1 } @operations;

  foreach my $module (_modules(@operations)) {
    my ($fragment, $file) = _load_fragment($module);
    next if !$fragment;
    _merge_fragment($spec, $fragment, $file, \%routed);
  }

  _mark_multi_segment($spec, @operations);

  return $spec;
}

# The documented operation that serves a request, as {method, path} with
# path in its OpenAPI form, or undef if the spec does not describe one.
# $path is relative to REST_PREFIX. Matching follows the router: a path
# parameter matches one segment, or several if it is listed under
# MULTI_SEGMENT_KEY, and paths with more literal segments win.
sub match_operation {
  my ($spec, $method, $path) = @_;
  $method = lc $method;

  my $paths = $spec->{paths} // {};
  my @candidates
    = sort { _literal_weight($b) <=> _literal_weight($a) || $a cmp $b }
    grep { ref $paths->{$_}{$method} eq 'HASH' } keys %$paths;

  foreach my $template (@candidates) {
    my $regex = _path_regex($template, $paths->{$template}{+MULTI_SEGMENT_KEY});
    return {method => $method, path => $template} if $path =~ $regex;
  }

  return undef;
}

# A regex matching the request paths an OpenAPI path template describes.
sub _path_regex {
  my ($template, $multi_segment) = @_;
  my %multi = map { $_ => 1 } @{$multi_segment // []};

  my $regex = join '',
    map { /^\{(.+)\}$/ ? ($multi{$1} ? '.+' : '[^/]+') : quotemeta }
    split /(\{[^}]+\})/, $template;

  return qr/^$regex$/;
}

# For every controller that has a fragment: the routed operations the
# fragment does not describe, and the operations it describes that have no
# route. Both lists are empty when a fragment is complete and current.
sub coverage {
  my ($routes) = @_;

  my @operations = rest_operations($routes);
  my %report;

  foreach my $module (_modules(@operations)) {
    my ($fragment, $file) = _load_fragment($module);
    next if !$fragment;

    my %routed = map { _op_key($_->{method}, $_->{path}) => 1 }
      grep { $_->{module} eq $module } @operations;
    my %documented = map { $_ => 1 } _fragment_op_keys($fragment);

    $report{$module} = {
      file         => $file,
      undocumented => [sort grep { !$documented{$_} } keys %routed],
      unrouted     => [sort grep { !$routed{$_} } keys %documented],
    };
  }

  return \%report;
}

# Every documentable REST operation as {method, path, module, action,
# multi_segment}, where path is in OpenAPI form relative to REST_PREFIX,
# module is the controller class that handles it and multi_segment lists the
# path parameters that may contain a /. Callback routes (such as the catch-all
# for unknown resources) have no controller and are skipped.
sub rest_operations {
  my ($routes) = @_;

  my @operations;
  my @pending = @{$routes->children};
  while (my $route = shift @pending) {
    if (@{$route->children}) {
      push @pending, @{$route->children};
      next;
    }

    my ($path, $multi_segment) = _route_path($route);
    next if $path !~ s{^\Q@{[REST_PREFIX]}\E(?=/)}{};

    my $module = _controller_module($routes, $route->to->{controller});
    next if !$module;

    foreach my $method (grep { _is_method($_) } map {lc} @{$route->methods // []}) {
      push @operations,
        {
        method        => $method,
        path          => $path,
        module        => $module,
        action        => $route->to->{action},
        multi_segment => $multi_segment,
        };
    }
  }

  return @operations;
}

# The full path of a route, including its parents, with every Mojo
# placeholder (:name, *name, #name, <name:type>) written as {name}.
sub openapi_path {
  my ($route) = @_;
  my ($path)  = _route_path($route);
  return $path;
}

# The OpenAPI path of a route and the names of its wildcard placeholders.
sub _route_path {
  my ($route) = @_;

  my @chain;
  for (my $r = $route; $r; $r = $r->parent) {
    unshift @chain, $r;
  }

  my ($path, @multi_segment) = ('');
  foreach my $token (map { @{$_->pattern->tree} } @chain) {
    my ($type, $value, $kind) = @$token;
    $path
      .= $type eq 'slash'      ? '/'
      : $type eq 'text'        ? $value
      : $type eq 'placeholder' ? '{' . $value->[0] . '}'
      :   die "unexpected route token '$type' in " . $route->to_string;
    push @multi_segment, $value->[0]
      if $type eq 'placeholder' && ($kind // '') eq 'wildcard';
  }

  return ($path, \@multi_segment);
}

# Record on each documented path the parameters that may contain a /, so
# that match_operation (and clients) can tell /a/{b} from /a/{b}/c.
sub _mark_multi_segment {
  my ($spec, @operations) = @_;

  my %multi;
  foreach my $op (@operations) {
    next if !$spec->{paths}{$op->{path}};
    $multi{$op->{path}}{$_} = 1 for @{$op->{multi_segment}};
  }
  foreach my $path (sort keys %multi) {
    my @names = sort keys %{$multi{$path}};
    $spec->{paths}{$path}{+MULTI_SEGMENT_KEY} = \@names if @names;
  }
}

# The number of literal segments in an OpenAPI path, so that /bug/{id}/comment
# is tried before /bug/{id}/{field}.
sub _literal_weight {
  my ($template) = @_;
  return scalar grep { length && !/^\{/ } split m{/}, $template;
}

sub _is_method {
  my ($key) = @_;
  return any { $_ eq $key } HTTP_METHODS;
}

sub _op_key {
  my ($method, $path) = @_;
  return uc($method) . " $path";
}

sub _modules {
  my (@operations) = @_;
  my %seen;
  return sort grep { !$seen{$_}++ } map { $_->{module} } @operations;
}

# Resolve a route's controller name (V1::Component) to the loaded class that
# Mojolicious dispatches to (Bugzilla::API::V1::Component).
sub _controller_module {
  my ($routes, $controller) = @_;
  return undef if !defined $controller;

  foreach my $namespace (@{$routes->namespaces}) {
    my $class = "${namespace}::$controller";
    return $class if $INC{class_to_path($class)};
  }
  return undef;
}

sub _load_fragment {
  my ($module) = @_;

  my $pm = $INC{class_to_path($module)} // return;
  (my $file = Mojo::File->new($pm)->to_abs->to_string)
    =~ s/\.pm$/@{[FRAGMENT_SUFFIX]}/;
  return if !-f $file;

  my $fragment = _load_yaml($file);
  foreach my $key (keys %$fragment) {
    die "$file: unsupported top-level key '$key'\n"
      if !any { $_ eq $key } FRAGMENT_KEYS;
  }

  return ($fragment, $file);
}

sub _fragment_op_keys {
  my ($fragment) = @_;

  my @keys;
  my $paths = $fragment->{paths} // {};
  foreach my $path (keys %$paths) {
    foreach my $method (keys %{$paths->{$path}}) {
      push @keys, _op_key($method, $path) if _is_method($method);
    }
  }
  return @keys;
}

sub _merge_fragment {
  my ($spec, $fragment, $file, $routed) = @_;

  my $paths = $fragment->{paths} // {};
  foreach my $path (sort keys %$paths) {
    my $item = $paths->{$path};

    # Drop the operations that have no route, for example because they
    # belong to a route registered only under some condition.
    my @methods
      = grep { _is_method($_) && $routed->{_op_key($_, $path)} } keys %$item;
    next if !@methods;

    my %keep = map { $_ => 1 } @methods;
    foreach my $key (sort keys %$item) {
      next if _is_method($key) && !$keep{$key};
      die "$file: $path $key is already defined by another module\n"
        if exists $spec->{paths}{$path}{$key};
      $spec->{paths}{$path}{$key} = $item->{$key};
    }
  }

  my $components = $fragment->{components} // {};
  foreach my $section (sort keys %$components) {
    foreach my $name (sort keys %{$components->{$section}}) {
      die "$file: components/$section/$name is already defined\n"
        if exists $spec->{components}{$section}{$name};
      $spec->{components}{$section}{$name} = $components->{$section}{$name};
    }
  }

  foreach my $tag (@{$fragment->{tags} // []}) {
    die "$file: tag '$tag->{name}' is already defined\n"
      if any { $_->{name} eq $tag->{name} } @{$spec->{tags}};
    push @{$spec->{tags}}, $tag;
  }
}

sub _load_yaml {
  my ($file) = @_;

  # YAML true/false become JSON::PP booleans, which Mojo::JSON renders as
  # JSON true/false rather than 1 and "".
  local $YAML::XS::Boolean = 'JSON::PP';
  return YAML::XS::LoadFile($file);
}

1;

__END__

=head1 NAME

Bugzilla::API::OpenAPI - Generate an OpenAPI document for the REST API

=head1 SYNOPSIS

  use Bugzilla::API::OpenAPI qw(build_spec coverage match_operation);

  my $spec   = build_spec($app);              # served as /rest/openapi.json
  my $report = coverage($app->routes);        # used by t/api-openapi.t
  my $op     = match_operation($spec, 'GET', '/component/Firefox/General');
  # {method => 'get', path => '/component/{product}/{component}'}

=head1 DESCRIPTION

The spec is generated from two sources so that it cannot drift from the
code:

=over

=item * B<The router> decides which operations exist. Every leaf route under
C</rest> with a controller becomes an operation, its Mojo placeholders
converted to OpenAPI C<{name}> parameters.

=item * B<A YAML fragment> next to each controller describes them: summaries,
parameters, request bodies and response schemas. The fragment for
F<Bugzilla/API/V1/Component.pm> is F<Bugzilla/API/V1/Component.openapi.yaml>;
an extension's lives next to its F<lib/API/V1/*.pm> file in the same way.

=back

The shared parts (info, security schemes, the C<Error> schema and response)
are in F<Bugzilla/API/openapi.yaml>.

=head2 Documenting a controller

=over

=item 1. Create F<< <Controller>.openapi.yaml >> next to the controller.
It may only contain C<tags>, C<paths> and C<components>.

=item 2. Write the paths relative to C</rest>, with placeholders named as
in C<setup_routes>: C<< /component/:product/*component >> is
C<< /component/{product}/{component} >>.

=item 3. Run F<t/api-openapi.t>. As soon as a controller has a fragment the
test requires it to describe every route of that controller, and nothing
else, so missing or stale entries fail CI.

=item 4. Run the controller's F<qa/t/rest_*.t> tests (C<test_webservices>).
They check every response against the fragment's schemas, without
coercion, so a wrong type or a missing C<required> field fails them.

=back

Names in C<components> and C<tags> share one namespace across all
fragments, so prefix them with the controller (C<Component>,
C<ComponentCreate>).

=head1 FUNCTIONS

=head2 build_spec($app)

Returns the OpenAPI document as a hashref. Operations that are described but
not routed are left out.

=head2 match_operation($spec, $method, $path)

Returns the documented operation that serves C<$method $path> (relative to
C</rest>) as C<{method, path}>, or undef. F<qa/t/lib/QA/OpenAPI.pm> uses it
to validate the responses of the live REST tests against the spec.

=head2 coverage($routes)

Returns a hashref keyed by controller class, for controllers that have a
fragment, with C<file>, C<undocumented> and C<unrouted> lists of
C<"METHOD /path"> strings.

=head2 rest_operations($routes)

Returns the documentable REST operations as
C<{method, path, module, action, multi_segment}> hashrefs.

=head2 openapi_path($route)

Returns the full path of a Mojolicious route in OpenAPI form.

=cut
