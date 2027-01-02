/**
HTTP as a protocol, without I/O: messages, URLs, and an engine for HTTP/1.1 that
takes bytes and returns bytes. `docs/specs/http/SPEC.md` is its contract.
*/
module sparkles.http;

public import sparkles.http.credentials;
public import sparkles.http.dates;
public import sparkles.http.errors;
public import sparkles.http.fields;
public import sparkles.http.framing;
public import sparkles.http.http1;
public import sparkles.http.limits;
public import sparkles.base.memory_source : MemorySource;
public import sparkles.http.proxy;
public import sparkles.http.redirect;
public import sparkles.http.retry;
public import sparkles.http.states;
public import sparkles.http.syntax;
public import sparkles.http.url;
