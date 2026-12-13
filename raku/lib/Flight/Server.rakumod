unit module Flight::Server;

use Flight::App;
use Flight::Config;

sub run-server(%env = %*ENV) is export {
    my $cfg = load-config(%env);
    my $server = open-flight($cfg);

    my Proc::Async $vite;
    if $cfg.mode eq 'development' {
        $vite = Proc::Async.new('npx', 'vite', '--port', '3001', '--host', '0.0.0.0');
        $vite.stdout.tap(-> $v { print $v });
        $vite.stderr.tap(-> $v { $*ERR.print($v) });
        $vite.start(cwd => $cfg.app-home);
        say 'flight-raku: spawned Vite dev server on :3001';
    }

    react {
        whenever signal(SIGINT, SIGTERM) {
            say 'flight-raku: shutting down';
            $vite.kill(SIGTERM) if $vite.defined;
            $server.stop;
            done;
        }
    }
}
