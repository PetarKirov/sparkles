/**
Encrypted, authenticated connections over any byte stream: an engine over
OpenSSL or AWS-LC that takes bytes and returns bytes. `docs/specs/tls/SPEC.md`
is its contract.
*/
module sparkles.tls;

public import sparkles.tls.config;
public import sparkles.tls.engine;
public import sparkles.tls.errors;
public import sparkles.tls.memory;
public import sparkles.tls.name;
public import sparkles.tls.sessions;
public import sparkles.tls.trust;
public import sparkles.tls.verdict;
