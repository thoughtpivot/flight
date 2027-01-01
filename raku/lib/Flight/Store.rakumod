unit module Flight::Store;

role KVStore is export {
    method get(Str $key --> Str) { ... }
    method set(Str $key, Str $value, Int $ttl-sec) { ... }
    method del(Str $key) { ... }
}

class MemoryStore does KVStore is export {
    has %!entries;
    has Lock $!lock .= new;

    method get(Str $key --> Str) {
        $!lock.protect: {
            my $entry = %!entries{$key};
            return Str unless $entry.defined;
            if $entry<exp> && $entry<exp> < now {
                %!entries{$key}:delete;
                return Str;
            }
            return $entry<value>.Str;
        }
    }

    method set(Str $key, Str $value, Int $ttl-sec) {
        $!lock.protect: {
            %!entries{$key} = {
                value => $value,
                exp => $ttl-sec > 0 ?? (now + $ttl-sec) !! 0,
            };
        }
    }

    method del(Str $key) {
        $!lock.protect: {
            %!entries{$key}:delete;
        }
    }
}

sub parse-redis-url(Str $url --> Hash) is export {
    my $m = $url ~~ /^ 'redis://' [ [ $<user> = <-[:@]>+ ]? ':' $<pass> = <-[@]>+ '@' ]? $<host> = <-[:/]>+ [ ':' $<port> = \d+ ]? [ '/' $<db> = \d+ ]? $/;
    die "Invalid Redis URL: $url" unless $m;
    return {
        host => $m<host>.Str,
        port => $m<port> ?? $m<port>.Int !! 6379,
        user => $m<user> ?? $m<user>.Str !! Str,
        pass => $m<pass> ?? $m<pass>.Str !! Str,
        db => $m<db> ?? $m<db>.Int !! 0,
    };
}

class RedisStore does KVStore is export {
    has Str $.host is required;
    has Int $.port = 6379;
    has Str $.user;
    has Str $.pass;
    has Int $.db = 0;
    has IO::Socket::INET $!sock;
    has Buf $!buf = Buf.new;
    has Lock $!lock .= new;

    method from-url(Str $url --> RedisStore) {
        my %cfg = parse-redis-url($url);
        return self.new(|%cfg);
    }

    method !ensure-connected() {
        return if $!sock.defined;
        $!buf = Buf.new;
        $!sock = IO::Socket::INET.new(:host($!host), :port($!port));
        if $!pass.defined {
            if $!user.defined {
                self!command('AUTH', $!user, $!pass);
            } else {
                self!command('AUTH', $!pass);
            }
        }
        if $!db > 0 {
            self!command('SELECT', ~$!db);
        }
    }

    method !disconnect() {
        if $!sock.defined {
            try $!sock.close;
            $!sock = IO::Socket::INET;
        }
        $!buf = Buf.new;
    }

    method !encode-command(*@args --> Buf) {
        my $out = Buf.new("*{~@args.elems}\r\n".encode('ascii'));
        for @args -> $arg {
            my $bytes = $arg.Str.encode('utf-8');
            $out.append("\${$bytes.bytes}\r\n".encode('ascii'));
            $out.append($bytes);
            $out.append("\r\n".encode('ascii'));
        }
        return $out;
    }

    method !read-more() {
        my $chunk = $!sock.recv(65536, :bin);
        die "Redis connection closed" if !$chunk.defined || $chunk.bytes == 0;
        $!buf.append($chunk);
    }

    method !read-line(--> Str) {
        loop {
            my $len = $!buf.bytes;
            if $len >= 2 {
                for 0 ..^ ($len - 1) -> $i {
                    if $!buf[$i] == 13 && $!buf[$i + 1] == 10 {
                        my $line = $!buf.subbuf(0, $i).decode('utf-8');
                        $!buf = $!buf.subbuf($i + 2);
                        return $line;
                    }
                }
            }
            self!read-more();
        }
    }

    method !read-exact(Int $n --> Buf) {
        while $!buf.bytes < $n {
            self!read-more();
        }
        my $slice = $!buf.subbuf(0, $n);
        $!buf = $!buf.subbuf($n);
        return $slice;
    }

    method !read-reply() {
        my $line = self!read-line();
        my $prefix = $line.substr(0, 1);
        my $rest = $line.substr(1);
        given $prefix {
            when '+' { return $rest }
            when '-' { die "Redis error: $rest" }
            when ':' { return $rest.Int }
            when '$' {
                my $len = $rest.Int;
                return Str if $len < 0;
                my $data = self!read-exact($len);
                self!read-exact(2); # trailing \r\n
                return $data.decode('utf-8');
            }
            default { die "Unexpected RESP reply: $line" }
        }
    }

    method !command(*@args) {
        my $payload = self!encode-command(|@args);
        $!sock.write($payload);
        return self!read-reply();
    }

    method !run(*@args) {
        $!lock.protect: {
            my $attempt = 0;
            loop {
                $attempt++;
                try {
                    self!ensure-connected();
                    return self!command(|@args);
                }
                my $err = $!;
                self!disconnect();
                die $err if $attempt >= 2;
            }
        }
    }

    method get(Str $key --> Str) {
        my $res = self!run('GET', $key);
        return $res.defined ?? $res.Str !! Str;
    }

    method set(Str $key, Str $value, Int $ttl-sec) {
        if $ttl-sec > 0 {
            self!run('SET', $key, $value, 'EX', ~$ttl-sec);
        } else {
            self!run('SET', $key, $value);
        }
    }

    method del(Str $key) {
        self!run('DEL', $key);
    }
}

class FallbackStore does KVStore is export {
    has KVStore $.primary is required;
    has KVStore $.fallback is required;
    has Str $.label is required;
    has Bool $!degraded = False;
    has Lock $!lock .= new;

    method !trip($err) {
        $!lock.protect: {
            return if $!degraded;
            $!degraded = True;
            note "flight-raku: $!label store degraded to in-memory (Redis error): {$err.message}";
        }
    }

    method get(Str $key --> Str) {
        return $!fallback.get($key) if $!degraded;
        my $res = try $!primary.get($key);
        if $! {
            self!trip($!);
            return $!fallback.get($key);
        }
        return $res;
    }

    method set(Str $key, Str $value, Int $ttl-sec) {
        return $!fallback.set($key, $value, $ttl-sec) if $!degraded;
        try $!primary.set($key, $value, $ttl-sec);
        if $! {
            self!trip($!);
            $!fallback.set($key, $value, $ttl-sec);
        }
    }

    method del(Str $key) {
        return $!fallback.del($key) if $!degraded;
        try $!primary.del($key);
        if $! {
            self!trip($!);
            $!fallback.del($key);
        }
    }
}

sub create-store(Str $redis-url, Str $label --> KVStore) is export {
    my $memory = MemoryStore.new;
    return $memory unless $redis-url.defined && $redis-url ne '';
    my $redis = try RedisStore.from-url($redis-url);
    if $! {
        note "flight-raku: $label store could not init Redis, using in-memory: {$!.message}";
        return $memory;
    }
    return FallbackStore.new(primary => $redis, fallback => $memory, :$label);
}
