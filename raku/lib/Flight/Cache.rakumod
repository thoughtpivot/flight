unit module Flight::Cache;

use JSON::Fast;
use Flight::Config;
use Flight::Middleware;
use Flight::Store;

sub cacheable-content-type(Str $ct --> Bool) {
    return so ($ct ~~ /:i ^ [ 'text/' | 'application/' [ 'json' | 'javascript' | .* '+json' ] ] /);
}

sub cache(Flight::Config::CacheConfig $cfg, Flight::Store::KVStore $store --> Callable) is export {
    return sub (Flight::Request $req, &next --> Flight::Response) {
        return &next() unless $req.method eq 'GET' || $req.method eq 'HEAD';

        my $search = ($req.query.defined && $req.query ne '') ?? "?{$req.query}" !! '';
        my $key = "cash:{$req.path}$search";
        my $hit = $store.get($key);
        if $hit.defined {
            my $entry = try from-json($hit);
            if $entry.defined && $entry ~~ Associative {
                my $res = Flight::Response.new(
                    status => ($entry<status> // 200).Int,
                    body => ($req.method eq 'HEAD' ?? Nil !! ($entry<body> // '').Str),
                );
                if $entry<headers> ~~ Positional {
                    for @($entry<headers>) -> $pair {
                        if $pair ~~ Positional && $pair.elems >= 2 {
                            $res.append-header($pair[0].Str, $pair[1].Str);
                        }
                    }
                }
                $res.set-header('x-flight-cache', 'HIT');
                return $res;
            }
        }

        my $res = &next();
        return with-headers($res, { 'x-flight-cache' => 'MISS' }) if is-streaming-response($res);

        my $cc = $res.header('cache-control') // '';
        if $res.status == 200 && $req.method eq 'GET' && ($cc ~~ / 'max-age=' (\d+) /) {
            my Int $ttl = min($0.Int, $cfg.max-ttl);
            my $ct = $res.header('content-type') // '';
            if $ttl > 0 && cacheable-content-type($ct) {
                my $body = $res.body-bytes.decode('utf-8');
                my @hdrs = $res.headers.map({ [ .key.Str, .value.Str ] });
                my %entry = (
                    status => 200,
                    headers => @hdrs,
                    body => $body,
                );
                $store.set($key, to-json(%entry, :!pretty), $ttl);
            }
        }

        return with-headers($res, { 'x-flight-cache' => 'MISS' });
    };
}
