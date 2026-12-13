unit module Flight::Static;

use Flight::Middleware;

my constant %MIME-TYPES = (
    html => 'text/html; charset=utf-8',
    htm  => 'text/html; charset=utf-8',
    js   => 'application/javascript; charset=utf-8',
    mjs  => 'application/javascript; charset=utf-8',
    cjs  => 'application/javascript; charset=utf-8',
    css  => 'text/css; charset=utf-8',
    json => 'application/json; charset=utf-8',
    map  => 'application/json; charset=utf-8',
    svg  => 'image/svg+xml',
    png  => 'image/png',
    jpg  => 'image/jpeg',
    jpeg => 'image/jpeg',
    gif  => 'image/gif',
    webp => 'image/webp',
    ico  => 'image/x-icon',
    woff => 'font/woff',
    woff2 => 'font/woff2',
    ttf  => 'font/ttf',
    otf  => 'font/otf',
    txt  => 'text/plain; charset=utf-8',
    xml  => 'application/xml; charset=utf-8',
    wasm => 'application/wasm',
);

sub mime-for-path(IO::Path $path --> Str) {
    my $ext = $path.extension.lc;
    return %MIME-TYPES{$ext} // 'application/octet-stream';
}

sub last-segment-looks-like-file(Str $pathname --> Bool) {
    my $slash = $pathname.rindex('/');
    my $base = $slash.defined ?? $pathname.substr($slash + 1) !! $pathname;
    return $base.contains('.');
}

sub has-prefix(Str $pathname, Str $prefix --> Bool) {
    return True if $pathname eq $prefix;
    return True if $prefix ne '/' && $pathname.starts-with("$prefix/");
    return False;
}

sub decode-path(Str $raw --> Str) {
    my @bytes;
    my @chars = $raw.comb;
    my $i = 0;
    while $i < @chars.elems {
        if @chars[$i] eq '%' {
            die "Invalid percent encoding" if $i + 2 >= @chars.elems;
            my $hex = @chars[$i + 1] ~ @chars[$i + 2];
            die "Invalid percent encoding" unless $hex ~~ /^ <[0..9a..fA..F]> ** 2 $/;
            @bytes.push(:16($hex));
            $i += 3;
        } else {
            @bytes.append(@chars[$i].encode('utf-8').list);
            $i++;
        }
    }
    return Buf.new(@bytes).decode('utf-8');
}

sub normalize-posix(Str $path --> Str) {
    my @parts;
    for $path.split('/') -> $seg {
        next if $seg eq '' || $seg eq '.';
        if $seg eq '..' {
            @parts.pop if @parts.elems > 0;
        } else {
            @parts.push($seg);
        }
    }
    return '/' ~ @parts.join('/');
}

sub safe-target(Str $root, Str $pathname --> Str) is export {
    return Str if $pathname.contains("\0");
    my $base-io = $root.IO;
    my $base = normalize-posix($base-io.is-absolute ?? $base-io.Str !! $*CWD.add($root).Str);
    my $rel = $pathname.starts-with('/') ?? $pathname.substr(1) !! $pathname;
    my $target = normalize-posix("$base/$rel");
    return $target if $target eq $base || $target.starts-with("$base/");
    return Str;
}

sub make-static-handler(Str $dist-path, Str $mode, @deny-prefixes --> Callable) is export {
    my $root = safe-target($dist-path, '/');
    my $index-path = $root.IO.add('index.html');

    return sub (Flight::Request $req --> Flight::Response) {
        return Flight::Response unless $mode eq 'production';
        return Flight::Response unless $req.method eq 'GET' || $req.method eq 'HEAD';

        my $pathname = try decode-path($req.path);
        return Flight::Response.text('Bad Request', status => 400) if $!;

        for @deny-prefixes -> $prefix {
            return Flight::Response if has-prefix($pathname, $prefix);
        }

        my $target = safe-target($root, $pathname);
        return Flight::Response.text('Forbidden', status => 403) unless $target.defined;

        if $target ne $root {
            my $file = $target.IO;
            if $file.e && $file.f {
                my $ct = mime-for-path($file);
                if $req.method eq 'HEAD' {
                    return Flight::Response.empty(status => 200, headers => { 'content-type' => $ct });
                }
                return Flight::Response.blob($file.slurp(:bin), status => 200, content-type => $ct);
            }
        }

        my $accept = $req.header('accept') // '';
        my Bool $wants-html = $accept eq '' || $accept.contains('text/html') || $accept.contains('*/*');
        return Flight::Response if !$wants-html || last-segment-looks-like-file($pathname);

        if $index-path.e && $index-path.f {
            if $req.method eq 'HEAD' {
                return Flight::Response.empty(status => 200, headers => { 'content-type' => 'text/html; charset=utf-8' });
            }
            return Flight::Response.blob(
                $index-path.slurp(:bin),
                status => 200,
                content-type => 'text/html; charset=utf-8',
            );
        }

        return Flight::Response;
    };
}
