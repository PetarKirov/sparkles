#!/usr/bin/env dub
/+ dub.sdl:
    name "sparkles_large_view_probe"
    dependency "sparkles:ui" path="../../../../../.."
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
// Per-frame CPU cost of a large tree in sparkles:ui: flatten, build (treeView),
// layout, display list — all rows versus the explorer's window of rows.
// Probe for docs/research/ui-virtualization/immediate-mode-large-views.md.
// Usage: dub run --single probe.d -b checked --compiler=ldc2 -- <scenario> <N> [frames]
import core.time : MonoTime;
import std.algorithm : min, max, sort;
import std.conv : to, text;
import std.stdio : writefln, stderr;

import sparkles.base.term_color : RgbColor;
import sparkles.ui.cmd_buffer : CmdBuffer;
import sparkles.ui.components.tree_widget : flatten, FlatTreeRow, TreeData, TreeGlyphs, treeView;
import sparkles.ui.components.tree_view : measureContent, TreeViewState;
import sparkles.ui.display_list : buildDisplayListInto;
import sparkles.ui.geometry : Constraints, SizeSpec;
import sparkles.ui.layout : layout, LayoutStore, CellMeasure;
import sparkles.ui.style : defaultTwoslashPalette, Slot;
import sparkles.ui.widget : Builder, Widget, WidgetKind;

enum FANOUT = 16;
enum bodyRows = 48;

struct Item
{
    string label;
    string icon;
    string badge;
    enum badgeRight = true;
}

void main(string[] args)
{
    const sc = args[1];
    const n = args[2].to!uint;
    const isAll = sc == "all" || sc == "labels_all";
    const frames = args.length > 3 ? args[3].to!int : isAll ? max(3, min(100, 200_000 / n)) : 200;

    TreeData!Item data;
    foreach (i; 0 .. n)
    {
        const dir = cast(ulong) i * FANOUT + 1 < n;
        const parent = i == 0 ? uint.max : (i - 1) / FANOUT;
        data.add(Item(dir ? text("dir_", i) : text("file_", i, ".rs"), dir ? " " : " ",
            dir ? "(16 members, 4.0 KiB)" : "(regular, 1.2 KiB)"), parent);
    }
    string[] labels = new string[n];
    foreach (i; 0 .. n)
        labels[i] = text("Row ", i, " of ", n, ": some_file_name.rs");

    auto t0 = MonoTime.currTime;
    auto rows = flatten(data, (uint) => true);
    const flattenUs = (MonoTime.currTime - t0).total!"usecs";

    if (sc == "reflatten")
    {
        // The explorer's `reflatten` minus `syncFolders`: flatten + measureContent, per disclosure change.
        double[] tf, tm;
        TreeViewState!string st;
        foreach (f; 0 .. frames)
        {
            auto a = MonoTime.currTime;
            st.rows = flatten(data, (uint) => true);
            auto m = MonoTime.currTime;
            measureContent(st, data);
            auto e = MonoTime.currTime;
            tf ~= (m - a).total!"nsecs" / 1e3;
            tm ~= (e - m).total!"nsecs" / 1e3;
        }
        tf.sort(); tm.sort();
        writefln("reflatten\tN=%s\tframes=%s\tflatten_median_us=%.0f\tmeasureContent_median_us=%.0f\tcontentCols=%s", n, frames, tf[$ / 2], tm[$ / 2], st.contentCols);
        return;
    }
    const pal = defaultTwoslashPalette();
    const fg = RgbColor(255, 255, 255), bg = RgbColor(0, 0, 0);
    Builder b;
    LayoutStore store;
    CmdBuffer ops;
    double[] tb, tl, td, tt;
    size_t nodes, nops;
    foreach (f; 0 .. frames)
    {
        size_t top = 0;
        if (sc == "window_scroll")
            top = (cast(size_t) f * bodyRows) % max(1, rows.length - bodyRows);
        const last = isAll ? rows.length : min(rows.length, top + bodyRows + 1);
        auto s = MonoTime.currTime;
        b.reset();
        uint body_;
        if (sc.length > 6 && sc[0 .. 6] == "labels")
        {
            uint[] ids = new uint[](last - top);
            foreach (i; top .. last)
                ids[i - top] = b.add(Widget(kind: WidgetKind.text, text: labels[i]));
            body_ = b.container(WidgetKind.column, ids);
        }
        else
            body_ = treeView(b, data, rows[top .. last], (uint) => true, uint.max,
                TreeGlyphs(closed: "", open: "", leaf: ""));
        auto vp = Widget(kind: WidgetKind.column, children: [body_], clipY: true,
            width: SizeSpec.grow(), height: SizeSpec.fixed(bodyRows));
        auto tree = b.finish(b.add(vp));
        auto s1 = MonoTime.currTime;
        auto frames_ = layout(tree, Constraints(160, bodyRows), CellMeasure.init, store);
        auto s2 = MonoTime.currTime;
        ops.reset();
        buildDisplayListInto(tree, frames_, pal, fg, bg, ops);
        auto s3 = MonoTime.currTime;
        tb ~= (s1 - s).total!"nsecs" / 1e3;
        tl ~= (s2 - s1).total!"nsecs" / 1e3;
        td ~= (s3 - s2).total!"nsecs" / 1e3;
        tt ~= (s3 - s).total!"nsecs" / 1e3;
        nodes = tree.nodes.length;
        nops = ops.length;
    }
    double pct(double[] v, double q) { auto w = v[min(1, $ - 1) .. $].dup; w.sort(); return w[min($ - 1, cast(size_t)(q * ($ - 1)))]; }
    double med(double[] v) { auto w = v[min(1, $ - 1) .. $].dup; w.sort(); return w[$ / 2]; }
    writefln("%s\tN=%s\tframes=%s\tflat_rows=%s\tnodes=%s\tops=%s\tfirst_us=%.0f\tmedian_us=%.1f\tbuild_us=%.1f\tlayout_us=%.1f\tdl_us=%.1f\tflatten_us=%s\twidget_bytes=%s\tp99_us=%.0f\tmax_us=%.0f",
        sc, n, frames, rows.length, nodes, nops, tt[0], med(tt), med(tb), med(tl), med(td), flattenUs, Widget.sizeof, pct(tt, 0.99), pct(tt, 1.0));
}
