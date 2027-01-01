use Flight::Middleware;

{
    '/api/hello' => {
        GET => sub ($req) {
            Flight::Response.json({ message => 'Hello from Flight + Raku' });
        },
    },
}
