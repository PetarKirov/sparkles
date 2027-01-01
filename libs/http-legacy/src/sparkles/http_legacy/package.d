/**
`sparkles:http-legacy` — the small HTTP/1.1 server that the one of
`docs/specs/http` replaces (HTTP-D18).
Import `sparkles.http_legacy` for the whole surface.
*/
module sparkles.http_legacy;

public import sparkles.http_legacy.message;

version (linux)
{
    public import sparkles.http_legacy.server;
}
