unit module Flight::Session;

use Crypt::Random;
use Digest::HMAC;
use JSON::Fast;
use MIME::Base64;
use OpenSSL::Digest;
use Flight::Config;
use Flight::Middleware;
use Flight::Store;

sub hmac-b64url(Str $value, Str $secret --> Str) {
    my $mac = hmac($secret, $value, &sha256);
    return MIME::Base64.encode($mac, :oneline)
        .trans('+' => '-', '/' => '_')
        .subst(/ '=' + $ /, '');
}

sub sign(Str $value, Str $secret --> Str) is export {
    return $value ~ '.' ~ hmac-b64url($value, $secret);
}

sub timing-safe-equal(Str $a, Str $b --> Bool) {
    my $ba = $a.encode('utf-8');
    my $bb = $b.encode('utf-8');
    return False if $ba.bytes != $bb.bytes;
    my Int $diff = 0;
    for ^$ba.bytes -> $i {
        $diff +|= ($ba[$i] +^ $bb[$i]);
    }
    return $diff == 0;
}

sub unsign(Str $signed, Str $secret --> Str) is export {
    my $idx = $signed.rindex('.');
    return Str unless $idx.defined;
    my $value = $signed.substr(0, $idx);
    my $mac = $signed.substr($idx + 1);
    my $expected = hmac-b64url($value, $secret);
    return timing-safe-equal($mac, $expected) ?? $value !! Str;
}

sub uri-decode(Str $s --> Str) {
    my @bytes;
    my @chars = $s.comb;
    my $i = 0;
    while $i < @chars.elems {
        if @chars[$i] eq '%' && $i + 2 < @chars.elems {
            my $hex = @chars[$i + 1] ~ @chars[$i + 2];
            if $hex ~~ /^ <[0..9a..fA..F]> ** 2 $/ {
                @bytes.push(:16($hex));
                $i += 3;
                next;
            }
        }
        @bytes.append(@chars[$i].encode('utf-8').list);
        $i++;
    }
    return Buf.new(@bytes).decode('utf-8');
}

sub uri-encode(Str $s --> Str) {
    my $out = '';
    for $s.encode('utf-8').list -> $b {
        my $c = $b.chr;
        if $c ~~ /^ <[A..Za..z0..9\-_.~]> $/ {
            $out ~= $c;
        } else {
            $out ~= sprintf('%%%02X', $b);
        }
    }
    return $out;
}

sub parse-cookies(Str $header --> Hash) is export {
    my %cookies;
    return %cookies unless $header.defined && $header ne '';
    for $header.split(';') -> $part {
        my $eq = $part.index('=');
        next unless $eq.defined;
        my $name = $part.substr(0, $eq).trim;
        my $val = $part.substr($eq + 1).trim;
        if $name ne '' {
            %cookies{$name} = try { uri-decode($val) } // $val;
        }
    }
    return %cookies;
}

sub serialize-cookie(Str $name, Str $value, Int $max-age-sec --> Str) is export {
    return (
        "$name={uri-encode($value)}",
        'Path=/',
        'HttpOnly',
        'SameSite=Lax',
        "Max-Age=$max-age-sec",
    ).join('; ');
}

sub random-uuid(--> Str) {
    my $bytes = crypt_random_buf(16);
    my @b = $bytes.list;
    @b[6] = (@b[6] +& 0x0f) +| 0x40;
    @b[8] = (@b[8] +& 0x3f) +| 0x80;
    my $hex = @b.map({ sprintf('%02x', $_) }).join;
    return "{substr($hex, 0, 8)}-{substr($hex, 8, 4)}-{substr($hex, 12, 4)}-{substr($hex, 16, 4)}-{substr($hex, 20, 12)}";
}

sub session(Flight::Config::SessionConfig $cfg, Flight::Store::KVStore $store --> Callable) is export {
    return sub (Flight::Request $req, &next --> Flight::Response) {
        my %cookies = parse-cookies($req.header('cookie'));
        my $raw = %cookies{$cfg.cookie};

        my Str $sid = Str;
        my %data;
        if $raw.defined && $raw ne '' {
            my $verified = unsign($raw, $cfg.secret);
            if $verified.defined {
                $sid = $verified;
                my $stored = $store.get("sess:$sid");
                if $stored.defined {
                    my $parsed = try from-json($stored);
                    if $parsed.defined && $parsed ~~ Associative {
                        %data = %$parsed;
                    }
                }
            }
        }

        my $before = to-json(%data, :!pretty, :sorted-keys);
        $req.session = %data;
        my $res = &next();
        my %after-data = $req.session;
        my $after = to-json(%after-data, :!pretty, :sorted-keys);
        my Bool $is-empty = $after eq '{}';

        if $sid.defined && $is-empty && $before ne '{}' {
            $store.del("sess:$sid");
            my $copy = $res.clone-with-headers({});
            $copy.append-header('set-cookie', serialize-cookie($cfg.cookie, '', 0));
            return $copy;
        }
        return $res if $is-empty;

        $sid = random-uuid() unless $sid.defined;
        $store.set("sess:$sid", $after, $cfg.ttl-sec);
        if !$raw.defined || (unsign($raw, $cfg.secret) // '') ne $sid {
            my $copy = $res.clone-with-headers({});
            $copy.append-header('set-cookie', serialize-cookie($cfg.cookie, sign($sid, $cfg.secret), $cfg.ttl-sec));
            return $copy;
        }
        return $res;
    };
}
