unit module Flight::Middleware;

need Compress::Zlib;
use JSON::Fast;
use Flight::Config;

class Flight::Request is export {
    has Str $.method is required;
    has Str $.path is required;
    has Str $.query = '';
    has Str $.target is required;
    has %.headers;
    has Str $.peer-address = 'local';
    has %.params;
    has %.session;
    has $.cro-request;

    method header(Str $name --> Str) {
        my $val = %!headers{$name.lc};
        return $val.defined ?? $val.Str !! Str;
    }

    method body-text(--> Promise) {
        return $!cro-request.defined ?? $!cro-request.body-text !! Promise.kept('');
    }

    method body-blob(--> Promise) {
        return $!cro-request.defined ?? $!cro-request.body-blob !! Promise.kept(Blob.new);
    }

    method body-json(--> Promise) {
        return self.body-text.then(-> $p {
            my $txt = $p.result;
            $txt.trim eq '' ?? Nil !! from-json($txt);
        });
    }
}

class Flight::Response is export {
    has Int $.status is rw = 200;
    has @.headers;
    has $.body is rw;
    has Bool $.streaming is rw = False;

    method new-with-headers(Int :$status = 200, :$body, :@headers, Bool :$streaming = False) {
        self.bless(:$status, :$body, :@headers, :$streaming);
    }

    method json($data, Int :$status = 200, :%headers --> Flight::Response) {
        my @hdrs = ('content-type' => 'application/json; charset=utf-8');
        for %headers.kv -> $k, $v {
            @hdrs.push($k.lc => $v.Str);
        }
        my $res = self.new(:$status, body => to-json($data, :!pretty));
        for @hdrs -> $p {
            $res.set-header($p.key, $p.value);
        }
        return $res;
    }

    method text(Str $text, Int :$status = 200, :%headers --> Flight::Response) {
        my $res = self.new(:$status, body => $text);
        $res.set-header('content-type', 'text/plain; charset=utf-8');
        for %headers.kv -> $k, $v {
            $res.set-header($k, $v.Str);
        }
        return $res;
    }

    method html(Str $html, Int :$status = 200, :%headers --> Flight::Response) {
        my $res = self.new(:$status, body => $html);
        $res.set-header('content-type', 'text/html; charset=utf-8');
        for %headers.kv -> $k, $v {
            $res.set-header($k, $v.Str);
        }
        return $res;
    }

    method blob(Blob $blob, Int :$status = 200, Str :$content-type = 'application/octet-stream', :%headers --> Flight::Response) {
        my $res = self.new(:$status, body => $blob);
        $res.set-header('content-type', $content-type);
        for %headers.kv -> $k, $v {
            $res.set-header($k, $v.Str);
        }
        return $res;
    }

    method sse(Supply $events, Int :$status = 200, :%headers --> Flight::Response) {
        my $res = self.new(:$status, body => $events, :streaming);
        $res.set-header('content-type', 'text/event-stream');
        $res.set-header('cache-control', 'no-cache');
        $res.set-header('connection', 'keep-alive');
        for %headers.kv -> $k, $v {
            $res.set-header($k, $v.Str);
        }
        return $res;
    }

    method empty(Int :$status = 204, :%headers --> Flight::Response) {
        my $res = self.new(:$status, body => Nil);
        for %headers.kv -> $k, $v {
            $res.set-header($k, $v.Str);
        }
        return $res;
    }

    method header(Str $name --> Str) {
        my $lc = $name.lc;
        for @!headers -> $p {
            return $p.value if $p.key.lc eq $lc;
        }
        return Str;
    }

    method set-header(Str $name, Str $value) {
        my $lc = $name.lc;
        @!headers = @!headers.grep({ .key.lc ne $lc }).Array;
        @!headers.push($lc => $value);
    }

    method append-header(Str $name, Str $value) {
        @!headers.push($name.lc => $value);
    }

    method is-event-stream(--> Bool) {
        my $ct = self.header('content-type') // '';
        return so ($ct ~~ /:i 'text/event-stream'/);
    }

    method is-streaming(--> Bool) {
        return True if $!streaming || self.is-event-stream || $!body ~~ Supply;
        return False;
    }

    method body-bytes(--> Blob) {
        return Buf.new unless $!body.defined;
        return $!body if $!body ~~ Blob;
        return $!body.Str.encode('utf-8');
    }

    method clone-with-headers(%extra --> Flight::Response) {
        my $copy = Flight::Response.new(
            status => $!status,
            body => $!body,
            streaming => $!streaming,
        );
        for @!headers -> $p {
            $copy.append-header($p.key, $p.value);
        }
        for %extra.kv -> $k, $v {
            $copy.set-header($k.Str, $v.Str);
        }
        return $copy;
    }
}

sub with-headers(Flight::Response $response, %extra --> Flight::Response) is export {
    return $response.clone-with-headers(%extra);
}

sub is-streaming-response(Flight::Response $response --> Bool) is export {
    return $response.is-streaming;
}

sub is-event-stream(Flight::Response $response --> Bool) is export {
    return $response.is-event-stream;
}

sub compose(@middlewares --> Callable) is export {
    return sub (Flight::Request $req, &core --> Flight::Response) {
        my &dispatch;
        &dispatch = sub (Int $index --> Flight::Response) {
            if $index >= @middlewares.elems {
                my $res = &core($req);
                return $res ~~ Promise ?? await($res) !! $res;
            }
            my $mw = @middlewares[$index];
            my $res = $mw($req, sub () { &dispatch($index + 1) });
            return $res ~~ Promise ?? await($res) !! $res;
        };
        return &dispatch(0);
    };
}

sub logger(--> Callable) is export {
    return sub (Flight::Request $req, &next --> Flight::Response) {
        my $start = now;
        my $res = &next();
        my $ms = ((now - $start) * 1000).fmt('%.1f');
        say "{$req.method} {$req.path} {$res.status} {$ms}ms";
        return $res;
    };
}

my constant %SECURITY-HEADERS = (
    'x-content-type-options' => 'nosniff',
    'x-frame-options' => 'SAMEORIGIN',
    'x-dns-prefetch-control' => 'off',
    'referrer-policy' => 'no-referrer',
    'x-download-options' => 'noopen',
    'x-permitted-cross-domain-policies' => 'none',
    'cross-origin-opener-policy' => 'same-origin',
    'origin-agent-cluster' => '?1',
);

sub security(Flight::Config::SecurityConfig $cfg --> Callable) is export {
    my %headers = %SECURITY-HEADERS;
    if $cfg.hsts {
        %headers<strict-transport-security> = "max-age={$cfg.hsts-max-age}; includeSubDomains";
    }
    return sub (Flight::Request $req, &next --> Flight::Response) {
        return with-headers(&next(), %headers);
    };
}

sub cors-headers(Flight::Request $req, Flight::Config::CorsConfig $cfg --> Hash) {
    my $req-origin = $req.header('origin');
    my $allow-origin = $cfg.origin eq '*'
        ?? ($cfg.credentials ?? ($req-origin // '*') !! '*')
        !! $cfg.origin;
    my $req-headers = $req.header('access-control-request-headers');
    my %headers = (
        'access-control-allow-origin' => $allow-origin,
        'access-control-allow-methods' => $cfg.methods,
        'access-control-allow-headers' => ($cfg.headers ne '' ?? $cfg.headers !! ($req-headers // '*')),
        'access-control-max-age' => ~$cfg.max-age,
    );
    if $cfg.credentials {
        %headers<access-control-allow-credentials> = 'true';
    }
    if $allow-origin ne '*' {
        %headers<vary> = 'Origin';
    }
    return %headers;
}

sub cors(Flight::Config::CorsConfig $cfg --> Callable) is export {
    return sub (Flight::Request $req, &next --> Flight::Response) {
        if $req.method eq 'OPTIONS' {
            return Flight::Response.empty(status => 204, headers => cors-headers($req, $cfg));
        }
        return with-headers(&next(), cors-headers($req, $cfg));
    };
}

sub compressible(Str $content-type --> Bool) {
    return so ($content-type ~~ /:i ^ [ 'text/' | 'application/' [ 'json' | 'javascript' | 'xml' | .* '+json' | .* '+xml' ] | 'image/svg' ] /);
}

sub append-vary(Str $existing, Str $value --> Str) {
    return $value unless $existing.defined && $existing ne '';
    my @parts = $existing.split(',').map(*.trim.lc);
    return $existing if $value.lc eq any(@parts);
    return "$existing, $value";
}

sub compress(Flight::Config::CompressionConfig $cfg --> Callable) is export {
    return sub (Flight::Request $req, &next --> Flight::Response) {
        my $res = &next();
        return $res if $req.method eq 'HEAD' || !$res.body.defined || $res.status == 204 || $res.status == 304;
        return $res if $res.header('content-encoding').defined;
        my $accept = $req.header('accept-encoding') // '';
        return $res unless $accept.contains('gzip');
        return $res if is-streaming-response($res);
        return $res unless compressible($res.header('content-type') // '');

        my $bytes = $res.body-bytes;
        return $res if $bytes.bytes < $cfg.threshold;

        my $gz = Compress::Zlib::Stream.new(:gzip);
        my $gzipped = $gz.deflate($bytes) ~ $gz.finish;

        my $copy = $res.clone-with-headers({
            'content-encoding' => 'gzip',
            'content-length' => ~$gzipped.bytes,
            'vary' => append-vary($res.header('vary'), 'Accept-Encoding'),
        });
        $copy.body = $gzipped;
        return $copy;
    };
}

sub client-key(Flight::Request $req, Bool $trust-proxy --> Str) is export {
    if $trust-proxy {
        my $forwarded = $req.header('x-forwarded-for');
        if $forwarded.defined && $forwarded ne '' {
            return $forwarded.split(',')[0].trim;
        }
        my $real-ip = $req.header('x-real-ip');
        if $real-ip.defined && $real-ip ne '' {
            return $real-ip.trim;
        }
    }
    return ($req.peer-address.defined && $req.peer-address ne '') ?? $req.peer-address !! 'local';
}

sub should-skip(Str $pathname, Str $method, @prefixes --> Bool) {
    return False unless $method eq 'GET' || $method eq 'HEAD';
    for @prefixes -> $prefix {
        return True if $pathname eq $prefix || $pathname.starts-with("$prefix/");
    }
    return False;
}

sub outside-scope(Str $pathname, @prefixes --> Bool) {
    return False unless @prefixes.elems > 0;
    for @prefixes -> $prefix {
        return False if $prefix eq '/' || $pathname eq $prefix || $pathname.starts-with("$prefix/");
    }
    return True;
}

sub rate-limit(Flight::Config::RateLimitConfig $cfg, &address-of --> Callable) is export {
    my %windows;
    my Lock $lock .= new;

    return sub (Flight::Request $req, &next --> Flight::Response) {
        my $pathname = $req.path;
        return &next() if outside-scope($pathname, $cfg.include-prefixes);
        return &next() if should-skip($pathname, $req.method, $cfg.skip-prefixes);

        my $now-ms = (now * 1000).Int;
        my $key = &address-of($req);

        my ($count, $reset-at);
        $lock.protect: {
            my $win = %windows{$key};
            if !$win.defined || $win<reset-at> <= $now-ms {
                $win = { count => 0, reset-at => $now-ms + $cfg.duration-ms };
                %windows{$key} = $win;
                if %windows.elems > 10000 {
                    for %windows.keys.list -> $k {
                        %windows{$k}:delete if %windows{$k}<reset-at> <= $now-ms;
                    }
                }
            }
            $win<count>++;
            $count = $win<count>;
            $reset-at = $win<reset-at>;
        };

        my $remaining = max(0, $cfg.max - $count);
        my $reset-sec = (($reset-at - $now-ms) / 1000).ceiling;
        $reset-sec = 1 if $reset-sec < 1;

        my %limit-headers = (
            'x-ratelimit-limit' => ~$cfg.max,
            'x-ratelimit-remaining' => ~$remaining,
            'x-ratelimit-reset' => ~$reset-sec,
        );

        if $count > $cfg.max {
            %limit-headers<retry-after> = ~$reset-sec;
            return Flight::Response.text('Too Many Requests', status => 429, headers => %limit-headers);
        }

        return with-headers(&next(), %limit-headers);
    };
}
