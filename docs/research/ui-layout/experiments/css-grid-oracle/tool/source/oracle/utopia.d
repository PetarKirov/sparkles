/**
 * The utopia.fyi demo fixture (part B's `engine-utopia`, NOTES.md "The
 * utopia.fyi demo") at 19 widths, with its text as em-sized atoms: every
 * word an empty `inline-block` of the word's Ahem box (`n`em × 1em, its
 * baseline 0.2em above its bottom, as Ahem's), a word space a 1em right
 * margin, and the soft wrap opportunity between two adjacent atomic inlines
 * as the break between words (all three engines take it; U+200B there made
 * Blink and WebKit start a line holding only the U+200B after an overflowing
 * word, and Gecko not). No glyph is laid out, so an engine that snaps Ahem's
 * advances at fractional sizes (WebKitGTK) still lays it out exactly and
 * passes the calibration probe (oracle.tier).
 */
module oracle.utopia;

import std.algorithm : map, splitter;
import std.array : array, join, replace;
import std.conv : to;
import std.format : format;

/// The widths part B recorded the glyph version at.
immutable int[] utopiaWidths = [210, 230, 270, 310, 350, 360, 390, 430, 470, 500, 510, 550, 590, 630, 670,
    686, 710, 750, 767];

/// A fluid length: `a` px at 210 px, `a + b` px at 686 px, linear (unclamped) in the container's width.
private string fl(double a, double b) => format!"calc(%gpx + %g * (100cqi - 210px) / 476)"(a, b);

/// `text` as atoms: one inline-block per word, adjacent, separated by a 1em margin.
string atoms(string text)
{
    auto words = text.splitter(' ').array;
    string[] out_;
    foreach (i, w; words)
        out_ ~= format!`<div style="display: inline-block; width: %dem; height: 1em; vertical-align: -0.2em;%s"></div>`(
            w.length, i + 1 < words.length ? " margin-right: 1em;" : "");
    return out_.join;
}

/// The gentest HTML of the demo at `width` px.
string utopiaHtml(int width)
{
    const sl = fl(12.5, 17.5), ml = fl(18.75, 11.25), xss = fl(9.375, 5.625), s = fl(12.5, 2.5);
    string card(string n, string text) => format!`            <div style="display: block; border-top-width: %s; border-right-width: %s; border-bottom-width: %s; border-left-width: %s; line-height: 1.35;">
                <div style="display: block; border-bottom-width: %s;">%s</div>
                <div style="display: block;">%s</div>
            </div>
`(s, s, s, s, fl(6.25, 1.25), atoms(n), atoms(text));

    return format!`<!DOCTYPE html>
<html lang="en">
<head>
    <script src="../../scripts/gentest/test_helper.js"></script>
    <link rel="stylesheet" type="text/css" href="../../scripts/gentest/test_base_style.css">
    <title>
        The utopia.fyi demo's layout (https://utopia.fyi/, its CSS values; our text as em-sized atoms) at %dpx
    </title>
</head>
<body>

<div id="test-root" style="display: block; width: %dpx; container-type: inline-size;">
    <div style="display: block; font-size: %s; line-height: 1.3;">
        <div style="display: block; max-width: 686px; margin: 0 auto; border-left-width: %s; border-right-width: %s; border-bottom-width: %s;">
            <div style="display: flex; align-items: center; justify-content: space-between; border-top-width: %s; border-bottom-width: %s; font-size: %s;">
                <div style="width: %s; height: %s; border-radius: 50%%;"></div>
                <div style="display: flex; align-items: center; justify-content: flex-end;">
                    <div style="display: block;">%s</div>
                    <div style="display: block; border-left-width: %s;">%s</div>
                    <div style="display: block; border-left-width: %s;">%s</div>
                </div>
            </div>
            <div style="display: block; border-top-width: %s; font-size: %s; line-height: 1.05;">%s</div>
            <div style="display: block; border-top-width: %s; font-size: %s;">%s</div>
            <div style="display: grid; border-top-width: %s; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: %s; overflow: hidden;">
%s            </div>
        </div>
    </div>
</div>

</body>
</html>
`(width, width, s, sl, sl, sl, ml, sl, fl(9.75, 2.75), fl(25, 5), fl(25, 5), atoms("Menu"), xss, atoms("Menu"),
        xss, atoms("Menu"), ml, fl(31, 17), atoms("Grow type and space smoothly without breakpoints"), ml, fl(15, 5),
        atoms("Rather than stacking up breakpoints to control every width, we can relax and let the layout flow, "
            ~ "using a steady and systematic approach to our type and spacing"), ml, sl,
        card("1", "Pick type and space scales for a small screen") ~ card("2", "Pick type and space scales for a large screen")
            ~ card("3", "Let the browser blend the two scales smoothly, based on the width of the current viewport"));
}

@("utopia.atoms")
unittest
{
    assert(atoms("ab c") == `<div style="display: inline-block; width: 2em; height: 1em; vertical-align: -0.2em; margin-right: 1em;"></div>`
        ~ `<div style="display: inline-block; width: 1em; height: 1em; vertical-align: -0.2em;"></div>`);
}
