unit module Flight::Backends;

use Cro::Transform;
use Flight::Middleware;

class DiscoveredBackends is export {
    has %.routes;
    has @.cro-routers;
}

sub is-route-fragment($value --> Bool) {
    return False unless $value ~~ Associative;
    my @keys = $value.keys;
    return False if @keys.elems == 0;
    return so @keys.all.starts-with('/');
}

sub find-backend-files(IO::Path $app-home, Set $excluded --> List) {
    my @found;
    return () unless $app-home.e && $app-home.d;

    my sub walk(IO::Path $dir, Str $rel-prefix) {
        my @entries = try { $dir.dir } // ();
        for @entries.sort(*.basename) -> $entry {
            next if $entry.l; # skip symlinks
            my $name = $entry.basename;
            my $rel = $rel-prefix eq '' ?? $name !! "$rel-prefix/$name";
            if $rel-prefix eq '' && $excluded{$name} {
                next;
            }
            if $entry.d {
                walk($entry, $rel);
            } elsif $entry.f && $name.ends-with('.backend.raku') {
                @found.push($rel => $entry.Str);
            }
        }
    }

    walk($app-home, '');
    return @found;
}

sub discover-backends(Str $app-home, @exclude-paths --> DiscoveredBackends) is export {
    my %routes;
    my @cro-routers;
    my $excluded = set(@exclude-paths);

    for find-backend-files($app-home.IO, $excluded) -> $pair {
        my $rel = $pair.key;
        my $abs = $pair.value;

        my $exported = try { EVALFILE($abs) };
        if $! {
            note "flight-raku: failed to load $rel: {$!.message}";
            next;
        }

        if !$exported.defined {
            note "flight-raku: $rel returned no routes — skipping";
            next;
        }

        if $exported ~~ Cro::Transform {
            @cro-routers.push($exported);
            say "flight-raku: mounted Cro router $rel";
            next;
        }

        if is-route-fragment($exported) {
            for $exported.kv -> $path, $methods {
                if $methods ~~ Callable {
                    %routes{$path} = $methods;
                } elsif $methods ~~ Associative {
                    my %merged;
                    if %routes{$path}.defined && %routes{$path} ~~ Associative {
                        %merged = %(%routes{$path});
                    }
                    for $methods.kv -> $m, $h {
                        %merged{$m.uc} = $h;
                    }
                    %routes{$path} = %merged;
                }
            }
            say "flight-raku: mounted backend $rel";
            next;
        }

        note "flight-raku: $rel did not return a route map or Cro router — skipping";
    }

    return DiscoveredBackends.new(:%routes, :@cro-routers);
}
