/**
`sparkles:rex` — the Rex control and terminal data client.

$(LREF RexEndpoint) parses and canonicalizes a server address;
$(LREF RexLoop) is the one thread that carries every connection;
$(LREF RexControl) speaks the control protocol (HELLO/WELCOME, requests,
events and session views); $(LREF RexDataStream) speaks the binary terminal
stream with $(LREF SnapshotBuffer) and $(LREF RexApcParser) framing it.
*/
module sparkles.rex;

public import sparkles.rex.control;
public import sparkles.rex.data;
public import sparkles.rex.endpoint;
public import sparkles.rex.errors;
public import sparkles.rex.json;
public import sparkles.rex.loop;
public import sparkles.rex.order;
public import sparkles.rex.socket : rexControlSubprotocol, rexTerminalSubprotocol;
public import sparkles.rex.ssh : RexSecretStore, RexSshAccess, RexSshAnswer, RexSshDesk, RexSshQuestion;
public import sparkles.rex.terminal;
public import sparkles.rex.view;
