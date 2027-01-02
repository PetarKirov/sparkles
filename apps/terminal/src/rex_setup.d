/**
Shared Rex launch resolution (`TRX2`, `TRX10`, `TRX11`): the desktop and
Android hosts both turn the effective configuration, command-line override and
`REX_SERVER` into the same controller.
*/
module rex_setup;

import settings : TerminalConfig, RexHostConfig;
import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.ssh : RexSshAccess, RexSshDesk;
import rex_host : RexController;
import rex_catalog : RexCatalogSpec;

/// The selected Rex host and the warnings its configuration produced.
struct RexLaunch
{
    bool enabled;
    RexEndpoint endpoint;
    string endpointText;
    string hostId;
    string label;
    string preferredSession;
    int timeoutMs = 8000;
    bool takeControl = true;
    bool reconnect = true;
    /// There is a saved host, which waits until the user opens it (`pauseRetries`).
    bool isOnDemand;
    string[] warnings;
}

/// What SSH needs to know of a saved host, or, with `RexHostConfig.init`, of an address
/// from the command line: the address's own login name wins over `sshUser`.
private RexSshAccess sshAccess(const ref TerminalConfig cfg, const RexHostConfig host, string id) @safe pure
    => RexSshAccess(hostId: id, label: host.label, user: host.sshUser, key: host.sshKey,
        hostKey: host.sshHostKey, agent: cfg.rex.ssh.agent);

/**
Forgets what SSH connections know of hosts that the settings no longer have as they
were: the approval of a host whose address, key or pin changed, and the secrets of one
that is gone. `known` are the hosts at the last call.
*/
void retireRexHosts(ref RexHostConfig[] known, const ref TerminalConfig cfg, RexSshDesk desk) @system
{
    foreach (const ref old; known)
    {
        bool isSame, isThere;
        foreach (const ref now; cfg.rex.hosts)
            if (now.id == old.id)
            {
                isThere = true;
                // Writing the approved key down as the pin takes nothing back.
                isSame |= now.endpoint == old.endpoint && now.sshUser == old.sshUser
                    && (now.sshHostKey == old.sshHostKey || !old.sshHostKey.length);
            }
        if (isSame)
            continue;
        auto was = RexEndpoint.parse(old.endpoint);
        if (!was.hasError && was.value.scheme == RexScheme.ssh)
            desk.distrust(was.value);
        if (!isThere && old.id.length && desk.store !is null)
            desk.store.forget(old.id);
    }
    known = cfg.rex.hosts.dup;
}

/// Validates every saved host, appending located warnings for malformed ones.
void validateRexHosts(const ref TerminalConfig cfg, ref string[] warnings)
{
    import std.conv : to;

    foreach (i, host; cfg.rex.hosts)
    {
        if (host.endpoint.length == 0)
        {
            warnings ~= "rex.hosts[" ~ i.to!string ~ "]: endpoint is empty";
            continue;
        }
        auto checked = RexEndpoint.parse(host.endpoint);
        if (checked.hasError)
            warnings ~= "rex.hosts[" ~ i.to!string ~ "]: " ~ checked.error.toString;
    }
}

// The id of a saved host without one.
private string canonical(string endpoint)
{
    auto ep = RexEndpoint.parse(endpoint);
    return ep.hasError ? null : ep.value.toString;
}

/// Resolves the endpoint: command line, then `REX_SERVER`, then the first host.
RexLaunch resolveRexLaunch(const ref TerminalConfig cfg, string cliEndpoint,
    string cliSession, string envEndpoint)
{
    RexLaunch l;
    validateRexHosts(cfg, l.warnings);
    l.preferredSession = cliSession;
    l.timeoutMs = cfg.rex.connection.connectTimeoutMs;

    l.reconnect = cfg.rex.connection.reconnect;

    string endpointText = cliEndpoint.length ? cliEndpoint : envEndpoint;
    RexSshAccess access = sshAccess(cfg, RexHostConfig.init, null);
    if (endpointText.length == 0 && cfg.rex.hosts.length)
    {
        const host = cfg.rex.hosts[0];
        if (host.pauseRetries)
        {
            l.isOnDemand = true;
            return l;
        }
        access = sshAccess(cfg, host, host.id.length ? host.id : canonical(host.endpoint));
        endpointText = host.endpoint;
        l.label = host.label;
        l.hostId = host.id;
        if (host.connectTimeoutMs > 0)
            l.timeoutMs = host.connectTimeoutMs;
        l.takeControl = host.takeControl;
    }
    if (endpointText.length == 0)
        return l;

    auto ep = RexEndpoint.parse(endpointText);
    if (ep.hasError)
    {
        l.warnings ~= "rex: " ~ ep.error.toString;
        return l;
    }
    l.enabled = true;
    l.endpoint = ep.value;
    if (ep.value.scheme == RexScheme.ssh)
        l.endpoint.ssh = access;
    l.endpointText = ep.value.toString;
    if (l.hostId.length == 0)
        l.hostId = l.endpointText;
    return l;
}

/// Builds the read-only catalog spec for every valid saved host.
RexCatalogSpec[] rexCatalogSpecs(const ref TerminalConfig cfg, string versionText) @system
{
    RexCatalogSpec[] specs;
    foreach (host; cfg.rex.hosts)
    {
        if (host.endpoint.length == 0)
            continue;
        auto ep = RexEndpoint.parse(host.endpoint);
        if (ep.hasError)
            continue;
        RexCatalogSpec spec;
        spec.endpoint = ep.value;
        spec.id = host.id.length ? host.id : ep.value.toString;
        if (ep.value.scheme == RexScheme.ssh)
            spec.endpoint.ssh = sshAccess(cfg, host, spec.id);
        spec.label = host.label.length ? host.label : spec.id;
        spec.versionText = versionText.length ? versionText : "dev";
        spec.timeoutMs = host.connectTimeoutMs > 0
            ? host.connectTimeoutMs : cfg.rex.connection.connectTimeoutMs;
        spec.requestTimeoutMs = cfg.rex.connection.requestTimeoutMs;
        spec.reconnect = cfg.rex.connection.reconnect && !host.pauseRetries;
        spec.isOnDemand = host.pauseRetries;
        spec.retryDelayMs = cfg.rex.connection.retryDelayMs;
        spec.takeControl = host.takeControl;
        specs ~= spec;
    }
    return specs;
}

/// Builds catalog specs for saved hosts plus the resolved active host when it is
/// not already one of them (a command-line or `REX_SERVER` endpoint).
RexCatalogSpec[] rexCatalogSpecs(const ref TerminalConfig cfg, string versionText,
    const ref RexLaunch active) @system
{
    auto specs = rexCatalogSpecs(cfg, versionText);
    if (!active.enabled)
        return specs;
    const id = active.hostId.length ? active.hostId : active.endpointText;
    foreach (ref spec; specs)
        if (spec.id == id)
            return specs;
    RexCatalogSpec spec;
    spec.endpoint = active.endpoint;
    spec.id = id;
    spec.label = active.label.length ? active.label : id;
    spec.versionText = versionText.length ? versionText : "dev";
    spec.timeoutMs = active.timeoutMs > 0 ? active.timeoutMs : cfg.rex.connection.connectTimeoutMs;
    spec.requestTimeoutMs = cfg.rex.connection.requestTimeoutMs;
    spec.reconnect = cfg.rex.connection.reconnect;
    spec.retryDelayMs = cfg.rex.connection.retryDelayMs;
    spec.takeControl = active.takeControl;
    specs ~= spec;
    return specs;
}

/// `TRX8`: prefers the saved session when it belongs to the resolved host.
void applySavedRexSession(ref RexLaunch l, const ref TerminalConfig cfg,
    string savedHostId, string savedSession) @safe pure nothrow @nogc
{
    if (!cfg.rex.workspace.restoreLast || l.preferredSession.length
        || savedSession.length == 0)
        return;
    const hostId = l.hostId.length ? l.hostId : l.endpointText;
    if (savedHostId.length && savedHostId != hostId)
        return;
    l.preferredSession = savedSession;
}

/// Builds the controller for a resolved launch.
RexController makeRexController(const ref RexLaunch l, const ref TerminalConfig cfg,
    string versionText)
{
    return new RexController(l.endpoint,
        l.hostId.length ? l.hostId : l.endpointText,
        l.label.length ? l.label : cfg.rex.clientLabel,
        versionText.length ? versionText : "dev",
        l.preferredSession.length ? l.preferredSession : null,
        l.timeoutMs, cfg.rex.connection.requestTimeoutMs, l.reconnect,
        cfg.rex.connection.retryDelayMs, l.takeControl);
}

/// Whether `ctl` already targets the resolved launch and connection settings.
bool matchesRexController(const RexController ctl, const ref RexLaunch l,
    const ref TerminalConfig cfg) @system
{
    if (ctl is null)
        return false;
    const hostId = l.hostId.length ? l.hostId : l.endpointText;
    const label = l.label.length ? l.label : cfg.rex.clientLabel;
    return ctl.endpoint == l.endpoint && ctl.hostId == hostId && ctl.label == label
        && ctl.timeoutMs == l.timeoutMs
        && ctl.requestTimeoutMs == cfg.rex.connection.requestTimeoutMs
        && ctl.reconnect == l.reconnect
        && ctl.retryDelayMs == cfg.rex.connection.retryDelayMs
        && ctl.takeControl == l.takeControl;
}

/// `REX_SERVER` when the platform exposes it; empty on platforms without it.
string rexEnvironmentEndpoint() @system
{
    import std.process : environment;

    try
        return environment.get("REX_SERVER", "");
    catch (Exception)
        return "";
}

///
@("rex_setup.resolveRexLaunch.priorityAndCanonicalHost")
@system unittest
{
    TerminalConfig cfg;
    RexHostConfig host;
    host.id = "host-1";
    host.label = "Desk";
    host.endpoint = "WS://Example.COM:80/";
    host.connectTimeoutMs = 2500;
    host.takeControl = false;
    cfg.rex.hosts = [host];

    auto saved = resolveRexLaunch(cfg, null, "session-1", null);
    assert(saved.enabled && saved.endpoint.host == "example.com" && saved.endpoint.port == 80);
    assert(saved.hostId == "host-1" && saved.label == "Desk" && saved.timeoutMs == 2500);
    assert(saved.preferredSession == "session-1" && !saved.takeControl);
    auto savedCtl = makeRexController(saved, cfg, "v");
    assert(!savedCtl.takeControl && matchesRexController(savedCtl, saved, cfg));

    auto cli = resolveRexLaunch(cfg, "wss://Other.EXAMPLE", null, null);
    assert(cli.enabled && cli.endpoint.scheme == RexScheme.tls && cli.endpoint.port == 443);
    assert(cli.hostId == "wss://other.example" && cli.timeoutMs == cfg.rex.connection.connectTimeoutMs);
    assert(cli.takeControl);

    auto env = resolveRexLaunch(cfg, null, null, "tcp://127.0.0.1:9000");
    assert(env.enabled && env.endpoint.host == "127.0.0.1" && env.endpoint.port == 9000);

    TerminalConfig distant;
    RexHostConfig box = {id: "box", label: "Box", endpoint: "ssh://dev@box:2222/run/r.sock", sshUser: "other",
        sshKey: "~/.ssh/box", sshHostKey: "SHA256:x"};
    distant.rex.hosts = [box];
    distant.rex.ssh.agent = "/run/agent";
    auto ssh = resolveRexLaunch(distant, null, null, null);
    assert(ssh.endpoint.ssh == RexSshAccess("box", "Box", "other", "~/.ssh/box", "SHA256:x", "/run/agent"));
    assert(ssh.endpoint.user == "dev" && ssh.reconnect);
    assert(rexCatalogSpecs(distant, "v")[0].endpoint == ssh.endpoint, "the connections are shared");
    auto sshCtl = makeRexController(ssh, distant, "v");
    assert(matchesRexController(sshCtl, ssh, distant));
    distant.rex.hosts[0].sshHostKey = "SHA256:y";
    const repinned = resolveRexLaunch(distant, null, null, null);
    assert(!matchesRexController(sshCtl, repinned, distant));
    // An address from the command line is no saved host: no key, no pin, nothing stored.
    assert(resolveRexLaunch(distant, "ssh://dev@box:2222/run/r.sock", null, null).endpoint.ssh
        == RexSshAccess(agent: "/run/agent"));
    distant.rex.hosts[0].pauseRetries = true;
    auto paused = resolveRexLaunch(distant, null, null, null);
    assert(!paused.enabled && paused.isOnDemand && paused.warnings.length == 0);
    assert(!rexCatalogSpecs(distant, "v")[0].reconnect && rexCatalogSpecs(distant, "v")[0].isOnDemand);

    auto bad = resolveRexLaunch(cfg, "http://host:80/extra", null, null);
    assert(!bad.enabled && bad.warnings.length == 1 && bad.warnings[0].length > 4);

    auto savedCfg = cfg;
    savedCfg.rex.workspace.restoreLast = true;
    auto restored = resolveRexLaunch(savedCfg, null, null, null);
    applySavedRexSession(restored, savedCfg, "host-1", "session-1");
    assert(restored.preferredSession == "session-1");
    auto cliWins = resolveRexLaunch(savedCfg, null, "session-cli", null);
    applySavedRexSession(cliWins, savedCfg, "host-1", "session-1");
    assert(cliWins.preferredSession == "session-cli");
    auto otherHost = resolveRexLaunch(savedCfg, null, null, null);
    applySavedRexSession(otherHost, savedCfg, "host-other", "session-1");
    assert(otherHost.preferredSession.length == 0);
    auto noRestore = savedCfg;
    noRestore.rex.workspace.restoreLast = false;
    auto fresh = resolveRexLaunch(noRestore, null, null, null);
    applySavedRexSession(fresh, noRestore, "host-1", "session-1");
    assert(fresh.preferredSession.length == 0);
    auto specs = rexCatalogSpecs(savedCfg, "v");
    assert(specs.length == 1 && specs[0].id == "host-1" && specs[0].label == "Desk");
    assert(specs[0].endpoint.host == "example.com" && specs[0].timeoutMs == 2500);
    assert(specs[0].versionText == "v" && !specs[0].takeControl);
    auto emptyCfg = TerminalConfig.init;
    auto activeSpecs = rexCatalogSpecs(savedCfg, "v", saved);
    assert(activeSpecs.length == 1, "a saved host is already catalogued");
    auto cliSpecs = rexCatalogSpecs(savedCfg, "v", cli);
    assert(cliSpecs.length == 2 && cliSpecs[1].id == "wss://other.example");
    assert(cliSpecs[1].label == "wss://other.example");
    auto envSpecs = rexCatalogSpecs(savedCfg, "v", env);
    assert(envSpecs.length == 2 && envSpecs[1].id == "tcp://127.0.0.1:9000");
    assert(rexCatalogSpecs(emptyCfg, "v").length == 0);
}
