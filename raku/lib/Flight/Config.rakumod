unit module Flight::Config;

class CorsConfig is export {
    has Bool $.enabled is required;
    has Str $.origin is required;
    has Str $.methods is required;
    has Str $.headers is required;
    has Bool $.credentials is required;
    has Int $.max-age is required;
}

class SecurityConfig is export {
    has Bool $.enabled is required;
    has Bool $.hsts is required;
    has Int $.hsts-max-age is required;
}

class CompressionConfig is export {
    has Bool $.enabled is required;
    has Int $.threshold is required;
}

class RateLimitConfig is export {
    has Bool $.enabled is required;
    has Int $.max is required;
    has Int $.duration-ms is required;
    has Bool $.trust-proxy is required;
    has Str @.skip-prefixes;
    has Str @.include-prefixes;
}

class SessionConfig is export {
    has Bool $.enabled is required;
    has Str $.secret is required;
    has Str $.cookie is required;
    has Int $.ttl-sec is required;
}

class CacheConfig is export {
    has Bool $.enabled is required;
    has Int $.max-ttl is required;
}

class Config is export {
    has Str $.mode is required;
    has Int $.port is required;
    has Str $.hostname is required;
    has Str $.app-home is required;
    has Str $.dist-path is required;
    has Str @.exclude-paths;
    has Str @.spa-deny-prefixes;
    has Str $.payload-limit is required;
    has Bool $.logging is required;
    has Int $.idle-timeout is required;
    has Str $.redis-url;
    has CorsConfig $.cors is required;
    has SecurityConfig $.security is required;
    has CompressionConfig $.compression is required;
    has RateLimitConfig $.rate-limit is required;
    has SessionConfig $.session is required;
    has CacheConfig $.cache is required;
}

sub parse-bool($value, Bool $fallback --> Bool) {
    return $fallback if !$value.defined || $value eq '';
    return so ($value eq '1' || $value eq 'true' || $value eq 'yes');
}

sub parse-num($value, Numeric $fallback --> Numeric) {
    return $fallback if !$value.defined || $value eq '';
    my $trimmed = $value.Str.trim;
    return $fallback if $trimmed eq '';
    my $parsed = try { +$trimmed };
    return $fallback if !$parsed.defined || $parsed ~~ NaN || $parsed == Inf || $parsed == -Inf;
    return $parsed;
}

sub parse-int($value, Int $fallback --> Int) {
    my $n = parse-num($value, $fallback);
    return $n.Int;
}

sub parse-idle-seconds($value --> Int) {
    return 10 if !$value.defined || $value.Str.trim eq '';
    my $trimmed = $value.Str.trim;
    my $parsed = try { +$trimmed };
    return 10 if !$parsed.defined || $parsed ~~ NaN || $parsed == Inf || $parsed == -Inf || $parsed < 0;
    return 0 if $parsed == 0;
    return min(255, max(1, $parsed.ceiling));
}

sub parse-prefixes($value, Str $fallback --> List) {
    my Str $raw = ($value.defined ?? $value.Str !! $fallback).trim;
    return () if $raw eq '';
    return $raw.split(',').map(*.trim).grep(*.chars > 0).map({
        .starts-with('/') ?? $_ !! "/$_"
    }).List;
}

sub resolve-abs(Str $path --> Str) {
    my $io = $path.IO;
    return $io.is-absolute ?? $io.cleanup.Str !! $*CWD.add($path).cleanup.Str;
}

sub load-config(%env = %*ENV --> Config) is export {
    my Str $mode = (%env<FLIGHT_MODE> // '') ne '' ?? %env<FLIGHT_MODE>.Str !! 'production';
    my Str $app-home = resolve-abs((%env<FLIGHT_APP_HOME> // '') ne '' ?? %env<FLIGHT_APP_HOME>.Str !! '.');
    my Str $dist-path = (%env<FLIGHT_DIST_PATH> // '') ne ''
        ?? resolve-abs(%env<FLIGHT_DIST_PATH>.Str)
        !! $app-home.IO.add('dist').cleanup.Str;

    my Str $exclude-raw = (%env<FLIGHT_EXCLUDE_PATHS> // '') ne ''
        ?? %env<FLIGHT_EXCLUDE_PATHS>.Str
        !! 'node_modules,dist';
    my Str @exclude-paths = $exclude-raw.split(',').map(*.trim).grep(*.chars > 0);

    my Str @spa-deny-prefixes = parse-prefixes(%env<FLIGHT_SPA_DENY_PREFIXES>, '/api,/health,/healthz');

    my Str $session-secret = (%env<FLIGHT_SESSION_SECRET> // '').Str;
    my Int $rate-max = parse-int(%env<FLIGHT_RATE_LIMIT_MAX>, 0);
    my Bool $rate-disable = parse-bool(%env<FLIGHT_RATE_LIMIT_DISABLE>, False);

    my Str @skip-prefixes = (
        |parse-prefixes(%env<FLIGHT_STATIC_PREFIXES>, '/assets,/fonts'),
        |parse-prefixes(%env<FLIGHT_RATE_LIMIT_EXCLUDE_PREFIXES>, ''),
    );
    my Str @include-prefixes = parse-prefixes(%env<FLIGHT_RATE_LIMIT_INCLUDE_PREFIXES>, '');

    my Str $redis-url = (%env<FLIGHT_REDIS_URL> // '') ne '' ?? %env<FLIGHT_REDIS_URL>.Str !! Str;

    return Config.new(
        :$mode,
        port => parse-int(%env<FLIGHT_PORT>, 3000),
        hostname => (%env<FLIGHT_HOSTNAME> // '') ne '' ?? %env<FLIGHT_HOSTNAME>.Str !! '0.0.0.0',
        :$app-home,
        :$dist-path,
        :@exclude-paths,
        :@spa-deny-prefixes,
        payload-limit => (%env<FLIGHT_PAYLOAD_LIMIT> // '') ne '' ?? %env<FLIGHT_PAYLOAD_LIMIT>.Str !! '1mb',
        logging => parse-bool(%env<FLIGHT_LOGGING>, $mode eq 'development'),
        idle-timeout => parse-idle-seconds(%env<FLIGHT_IDLE_TIMEOUT>),
        :$redis-url,
        cors => CorsConfig.new(
            enabled => parse-bool(%env<FLIGHT_CORS_ENABLED>, True),
            origin => (%env<FLIGHT_CORS_ORIGIN> // '') ne '' ?? %env<FLIGHT_CORS_ORIGIN>.Str !! '*',
            methods => (%env<FLIGHT_CORS_METHODS> // '') ne ''
                ?? %env<FLIGHT_CORS_METHODS>.Str
                !! 'GET,HEAD,POST,PUT,PATCH,DELETE,OPTIONS',
            headers => (%env<FLIGHT_CORS_HEADERS> // '').Str,
            credentials => parse-bool(%env<FLIGHT_CORS_CREDENTIALS>, False),
            max-age => parse-int(%env<FLIGHT_CORS_MAX_AGE>, 86400),
        ),
        security => SecurityConfig.new(
            enabled => parse-bool(%env<FLIGHT_SECURITY_ENABLED>, True),
            hsts => parse-bool(%env<FLIGHT_HSTS>, False),
            hsts-max-age => parse-int(%env<FLIGHT_HSTS_MAX_AGE>, 15552000),
        ),
        compression => CompressionConfig.new(
            enabled => parse-bool(%env<FLIGHT_COMPRESS_ENABLED>, True),
            threshold => parse-int(%env<FLIGHT_COMPRESS_THRESHOLD>, 1024),
        ),
        rate-limit => RateLimitConfig.new(
            enabled => (!$rate-disable && $rate-max > 0),
            max => $rate-max,
            duration-ms => parse-int(%env<FLIGHT_RATE_LIMIT_DURATION_MS>, 60000),
            trust-proxy => parse-bool(%env<FLIGHT_TRUST_PROXY>, False),
            :@skip-prefixes,
            :@include-prefixes,
        ),
        session => SessionConfig.new(
            enabled => $session-secret.chars > 0,
            secret => $session-secret,
            cookie => (%env<FLIGHT_SESSION_COOKIE> // '') ne '' ?? %env<FLIGHT_SESSION_COOKIE>.Str !! 'flight.sid',
            ttl-sec => parse-int(%env<FLIGHT_SESSION_TTL>, 86400),
        ),
        cache => CacheConfig.new(
            enabled => parse-bool(%env<FLIGHT_CACHE_ENABLED>, False),
            max-ttl => parse-int(%env<FLIGHT_CACHE_MAX_TTL>, 3600),
        ),
    );
}
