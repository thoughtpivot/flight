unit module Flight::App;

use Cro::HTTP::Request;
use Cro::HTTP::Response;
use Cro::HTTP::Server;
use Cro::Transform;
use Flight::Backends;
use Flight::Cache;
use Flight::Config;
use Flight::Middleware;
use Flight::Session;
use Flight::Static;
use Flight::Store;

class FlightServer is export {
    has Int $.port is required;
    has Str $.hostname is required;
    has $.cro-server is required;

    method stop() {
        $!cro-server.stop;
    }
}

sub compile-route-matcher(Str $pattern --> Hash) {
    my @segments = $pattern.split('/');
    my @param-names;
    my $has-params = False;
    for @segments -> $seg {
        if $seg.starts-with(':') && $seg.chars > 1 {
            $has-params = True;
            @param-names.push($seg.substr(1));
        }
    }
    return {
        pattern => $pattern,
        segments => @segments,
        has-params => $has-params,
    };
}

sub match-route(Str $path, %exact-routes, @param-routes) {
    if %exact-routes{$path}:exists {
        return (%exact-routes{$path}, {});
    }
    my @path-segs = $path.split('/');
    for @param-routes -> $entry {
        my @pat-segs = @($entry<segments>);
        next if @pat-segs.elems != @path-segs.elems;
        my %params;
        my Bool $ok = True;
        for ^@pat-segs.elems -> $i {
            my $pat = @pat-segs[$i];
            my $seg = @path-segs[$i];
            if $pat.starts-with(':') && $pat.chars > 1 {
                %params{$pat.substr(1)} = $seg;
            } elsif $pat ne $seg {
                $ok = False;
                last;
            }
        }
        return ($entry<target>, %params) if $ok;
    }
    return (Nil, {});
}

sub to-flight-request(Cro::HTTP::Request $cro-req --> Flight::Request) {
    my %headers;
    for $cro-req.headers -> $h {
        my $k = $h.name.lc;
        if %headers{$k}:exists {
            %headers{$k} ~= ', ' ~ $h.value;
        } else {
            %headers{$k} = $h.value;
        }
    }
    my $target = $cro-req.target // '/';
    my ($path, $query) = $target.split('?', 2);
    $path = '/' if !$path.defined || $path eq '';
    $query = '' unless $query.defined;
    my $peer = try { $cro-req.connection.peer-host } // 'local';

    return Flight::Request.new(
        method => $cro-req.method.uc,
        :$path,
        :$query,
        :$target,
        :%headers,
        peer-address => $peer.Str,
        cro-request => $cro-req,
    );
}

sub to-cro-response(Cro::HTTP::Request $cro-req, Flight::Response $res --> Cro::HTTP::Response) {
    my $cro-res = Cro::HTTP::Response.new(request => $cro-req, status => $res.status);
    for $res.headers -> $p {
        $cro-res.append-header($p.key, $p.value);
    }
    if $res.body.defined && $cro-req.method.uc ne 'HEAD' {
        if $res.body ~~ Supply {
            my $byte-supply = $res.body.map(-> $chunk {
                $chunk ~~ Blob ?? $chunk !! $chunk.Str.encode('utf-8')
            });
            $cro-res.set-body-byte-stream($byte-supply);
        } elsif $res.body ~~ Blob {
            $cro-res.set-body($res.body);
        } else {
            $cro-res.set-body($res.body.Str.encode('utf-8'));
        }
    }
    return $cro-res;
}

sub run-cro-router(Cro::Transform $router, Cro::HTTP::Request $cro-req --> Flight::Response) {
    my $in = Supplier.new;
    my $out = $router.transformer($in.Supply);
    my $p = Promise.new;
    my $vow = $p.vow;
    my $tap = $out.tap(
        -> $cro-res { $vow.keep($cro-res) unless $p.status ~~ Kept | Broken },
        quit => -> $err { $vow.break($err) unless $p.status ~~ Kept | Broken },
        done => { $vow.keep(Nil) unless $p.status ~~ Kept | Broken },
    );
    $in.emit($cro-req);
    $in.done;
    my $cro-res = await $p;
    $tap.close;
    return Flight::Response unless $cro-res.defined && $cro-res.status != 404;

    my $ct = $cro-res.header('content-type') // '';
    my Bool $streaming = so ($ct ~~ /:i 'text/event-stream'/);
    my $fres = Flight::Response.new(status => $cro-res.status, :$streaming);
    for $cro-res.headers -> $h {
        $fres.append-header($h.name, $h.value);
    }
    if $streaming {
        $fres.body = $cro-res.body-byte-stream;
    } else {
        my $blob = await $cro-res.body-blob;
        $fres.body = $blob if $blob.defined && $blob.bytes > 0;
    }
    return $fres;
}

class Flight::Application does Cro::Transform is export {
    has @.enabled;
    has &.handle is required;

    method consumes() { Cro::HTTP::Request }
    method produces() { Cro::HTTP::Response }

    method transformer(Supply $requests) {
        my &handler = &!handle;
        supply {
            whenever $requests -> Cro::HTTP::Request $cro-req {
                whenever start {
                    my $freq = to-flight-request($cro-req);
                    my $fres = try { &handler($freq, $cro-req) };
                    if $! {
                        note "flight-raku error: {$!.message}";
                        $fres = Flight::Response.text('Internal Server Error', status => 500);
                    }
                    to-cro-response($cro-req, $fres);
                } -> Cro::HTTP::Response $cro-res {
                    emit $cro-res;
                }
            }
        }
    }
}

sub create-app(Flight::Config::Config $cfg --> Flight::Application) is export {
    my $discovered = discover-backends($cfg.app-home, $cfg.exclude-paths);
    my @middlewares;
    my Str @enabled;

    if $cfg.logging {
        @middlewares.push(logger());
        @enabled.push('logging');
    }
    if $cfg.security.enabled {
        @middlewares.push(security($cfg.security));
        @enabled.push('security');
    }
    if $cfg.cors.enabled {
        @middlewares.push(cors($cfg.cors));
        @enabled.push('cors');
    }
    if $cfg.rate-limit.enabled {
        @middlewares.push(rate-limit($cfg.rate-limit, sub ($req) { client-key($req, $cfg.rate-limit.trust-proxy) }));
        @enabled.push("rateLimit({$cfg.rate-limit.max}/{$cfg.rate-limit.duration-ms}ms)");
    }
    if $cfg.compression.enabled {
        @middlewares.push(compress($cfg.compression));
        @enabled.push('compression');
    }
    if $cfg.session.enabled {
        @middlewares.push(session($cfg.session, create-store($cfg.redis-url, 'session')));
        @enabled.push('session');
    }
    if $cfg.cache.enabled {
        @middlewares.push(cache($cfg.cache, create-store($cfg.redis-url, 'cache')));
        @enabled.push('cache');
    }

    my &run = compose(@middlewares);
    my &serve-static = make-static-handler($cfg.dist-path, $cfg.mode, $cfg.spa-deny-prefixes);

    my %exact-routes;
    my @param-routes;
    for $discovered.routes.kv -> $pattern, $target {
        my %compiled = compile-route-matcher($pattern);
        if %compiled<has-params> {
            %compiled<target> = $target;
            @param-routes.push(%compiled);
        } else {
            %exact-routes{$pattern} = $target;
        }
    }

    my @cro-routers = $discovered.cro-routers;

    my &handle = sub (Flight::Request $req, Cro::HTTP::Request $cro-req --> Flight::Response) {
        # /healthz bypasses all middleware, matching flight-bun
        if $req.path eq '/healthz' && ($req.method eq 'GET' || $req.method eq 'HEAD') {
            return Flight::Response.text('ok', status => 200);
        }

        my ($matched, %params) = match-route($req.path, %exact-routes, @param-routes);
        if $matched.defined {
            $req.params = %params;
            if $matched ~~ Callable {
                return &run($req, sub ($r) { $matched($r) });
            } elsif $matched ~~ Associative {
                my $method-handler = $matched{$req.method};
                if $method-handler.defined {
                    return &run($req, sub ($r) { $method-handler($r) });
                }
                if $cfg.cors.enabled && $req.method eq 'OPTIONS' {
                    return &run($req, sub ($r) { Flight::Response.empty(status => 204) });
                }
                return &run($req, sub ($r) { Flight::Response.text('Method Not Allowed', status => 405) });
            }
        }

        return &run($req, sub ($r) {
            for @cro-routers -> $router {
                my $from-cro = run-cro-router($router, $cro-req);
                return $from-cro if $from-cro.defined;
            }
            my $static-res = &serve-static($r);
            return $static-res if $static-res.defined;
            return Flight::Response.text('Not Found', status => 404);
        });
    };

    return Flight::Application.new(:@enabled, :&handle);
}

sub allocate-ephemeral-port(Str $host --> Int) {
    my $sock = IO::Socket::INET.new(:localhost($host), :localport(0), :listen);
    my Int $port = $sock.localport;
    $sock.close;
    return $port;
}

sub open-flight(Flight::Config::Config $cfg, Int :$port, Str :$hostname --> FlightServer) is export {
    my Str $bind-host = $hostname // $cfg.hostname;
    my Int $req-port = $port.defined ?? $port !! $cfg.port;
    my Int $bind-port = $req-port == 0 ?? allocate-ephemeral-port($bind-host) !! $req-port;

    my $app = create-app($cfg);
    my $cro-server = Cro::HTTP::Server.new(
        host => $bind-host,
        port => $bind-port,
        application => $app,
    );
    $cro-server.start;

    my $dist = $cfg.mode eq 'production' ?? ", dist={$cfg.dist-path}" !! '';
    my $mw = $app.enabled.elems > 0 ?? $app.enabled.join(', ') !! 'none';
    my $redis = $cfg.redis-url.defined ?? ", redis={$cfg.redis-url}" !! ', redis=(in-memory)';
    say "flight-raku ({$cfg.mode}) listening on :$bind-port — app_home={$cfg.app-home}$dist";
    say "flight-raku: middleware [$mw], idleTimeout={$cfg.idle-timeout}s$redis";

    return FlightServer.new(port => $bind-port, hostname => $bind-host, :$cro-server);
}
