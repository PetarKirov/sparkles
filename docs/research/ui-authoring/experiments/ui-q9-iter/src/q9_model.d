/// UI-Q9 use cases: the model and messages both options' components share.
module q9_model;

import std.sumtype : SumType;

struct Item { ulong key; string label; }          // toolbar / menu / list items
struct VRow { ulong key; string text; }           // a virtual list row
struct DNode { ulong key; int x, y; string label; } // a diagram node
struct DEdge { ulong from, to; }
struct Field { string label, value; }
struct Section { string title; const(string)[] rows; }

struct PressItem { ulong key; }
struct ToggleMore {}
struct ToggleExpand { int index; }
struct SetSplit { int fraction; } // ×10 000
struct Drop { int index; }
alias Q9Msg = SumType!(PressItem, ToggleMore, ToggleExpand, SetSplit, Drop);
