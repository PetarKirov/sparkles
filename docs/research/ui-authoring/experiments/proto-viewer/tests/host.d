/**
The viewer's host half, against a stand-in host: what it tells the window
(its title) and where it draws on it (the HUD, the page's background).
*/
module host;

import sparkles.input : Event, Key, KeyEvent;

import adapter : Proto;
import viewer : Viewer, ViewerCli;

// The members of a ui-app host the viewer's input handling calls.
private struct FakeHost
{
    string[] titles;
    bool quitAsked;
    void title(in char[] t) { titles ~= t.idup; }
    void quit() { quitAsked = true; }
    void requestFrame() {}
}

/// Paging (F5/F6, PgUp/PgDn) retitles the window: its title named the page
/// the viewer opened with, whatever it showed later.
@("viewer.host.titleFollowsThePage")
@system unittest
{
    Viewer!Proto v;
    ViewerCli cli;
    cli.page = "flip";
    assert(v.configure(cli) is null);
    assert(v.windowTitle == "q9-grid · flip");
    FakeHost h;
    v.handle(h, Event(KeyEvent(key: Key.pageUp)));
    assert(h.titles == ["q9-grid · scroll"]);
    v.handle(h, Event(KeyEvent(key: Key.f6)));
    v.handle(h, Event(KeyEvent(key: Key.f6)));
    assert(h.titles == ["q9-grid · scroll", "q9-grid · flip", "q9-grid · splitter"]);
    v.handle(h, Event(KeyEvent(key: Key.f2))); // not a page change
    assert(h.titles.length == 3);
}
