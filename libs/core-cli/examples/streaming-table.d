#!/usr/bin/env dub
/+ dub.sdl:
name "streaming-table"
dependency "sparkles:core-cli" path="../../.."
targetPath "build"
    // Optimised, assertions live, `debug {}` blocks out — the build every nix
    // artifact uses. Neither `debug` (which compiles those blocks in) nor
    // `release` (which deletes assert *expressions*, side effects included).
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
// ci: run-always

module streaming_table_example;

// Animated `drawTable`: table layout is eager (column widths must scan all
// content), but emission is lazy — `drawTableChunks` yields the rendered table
// as a range of chunks, so pacing the iteration reveals the table piece by
// piece while the frame (borders, the heavy header rule, the spliced title and
// footer) rides along on the neighbouring content chunks.
//
// `--mode` picks the chunk granularity:
//
//   * cell (default)  `drawTableChunks!false` — one chunk per contentful cell
//                     field, revealed in reading order like a spreadsheet
//                     filling itself in
//   * line            `drawTableChunks!true` — one chunk per rendered line,
//                     like a classic query-result printer
//   * race            both granularities at once, stacked in a LiveRegion —
//                     one chunk each per tick, so the line-buffered pane
//                     visibly finishes first (piped runs print both plainly)
//
// The rows come from one of two sources:
//
//   * generated (default) — a styled fleet-status board: ANSI-styled statuses,
//     CJK + emoji regions, a decimal-aligned latency column, a colspan summary
//     row
//   * shell command       --command 'cmd' — each stdout line splits on
//     whitespace runs into columns (--columns N folds everything from field N
//     onward into the last column, e.g. `--command 'ps aux' --columns 11`);
//     the first line becomes the header row
//
// `--pace width` makes each pause proportional to the visible width the next
// chunk reveals (constant columns/second, so wide CJK cells take longer),
// instead of the default fixed delay per chunk.
//
//   dub run --single streaming-table.d
//   dub run --single streaming-table.d -- --mode line --delay 120
//   dub run --single streaming-table.d -- --mode race --delay 60
//   dub run --single streaming-table.d -- --preset heavy --rows 12
//   dub run --single streaming-table.d -- --pace width --delay 30
//   dub run --single streaming-table.d -- --tee /tmp/fleet.txt --delay 0
//   dub run --single streaming-table.d -- --command 'df -h' --max-width 100
//   dub run --single streaming-table.d -- --command 'ps aux' --columns 11 --max-width 120

import core.thread : Thread;
import core.time : dur;
import std.range.primitives : ElementType, empty, front, popFront, put;
import std.stdio : stderr, stdout, write;

import sparkles.core_cli.args : HelpInfo, Option, parseCli, reportCliError;
import sparkles.ui.components.table :
    builtinPresetNames, Cell, drawTable, drawTableChunks, presetGlyphs, TableBuilder,
    TableCells, TableProps;
import sparkles.base.text.writers : writeText;
import sparkles.base.styled_template : styledText, writeStyled;
import sparkles.base.text.grapheme : visibleWidth;
import sparkles.base.text.width : TextAlign;

/// Default number of generated data rows.
enum int fleetDefaultRows = 8;

struct CliParams
{
    @(Option("m|mode", description: "Chunk granularity: cell (one chunk per cell field), line, or race (line vs cell panes in a live region)"))
    string mode = "cell";

    @(Option("d|delay", description: "Animation delay per streamed chunk, in milliseconds"))
    int delayMs = 45;

    @(Option("pace", description: "Chunk pacing: fixed (delay ms per chunk) or width (delay ms per 10 visible columns)"))
    string pace = "fixed";

    @(Option("p|preset", description: "Glyph preset: rounded, square, ascii, double, heavy"))
    string preset = "rounded";

    @(Option("w|max-width", description: "Cap the table width in columns, 0 = expand to fit"))
    int maxWidth = 0;

    @(Option("r|rows", description: "Number of generated data rows (generated source only)"))
    int rows = fleetDefaultRows;

    @(Option("command", description: "Run this shell command; its stdout lines become the rows"))
    string command;

    @(Option("c|columns", description: "Fold command output into at most this many columns, 0 = one per whitespace run"))
    int columns = 0;

    @(Option("tee", description: "Also write the table to this file via the writer drawTable overload and check byte parity with the streamed output"))
    string tee;
}

/// A range that sleeps on each `popFront`, so consuming it animates output.
/// The delay is a function of the chunk *about to appear*, so pacing can be
/// uniform (a fixed pause per chunk) or proportional to how much text the next
/// chunk reveals (as if it were being typed).
struct DelayedRange(R)
{
    private R _src;
    private int delegate(ElementType!R) _delayFor;

    bool empty() => _src.empty;
    ElementType!R front() => _src.front;
    void popFront()
    {
        _src.popFront;
        if (!_src.empty)
            Thread.sleep(dur!"msecs"(_delayFor(_src.front)));
    }
}

// The delegate type is its own template parameter: IFTI cannot deduce `R`
// through `ElementType!R` in a parameter position.
auto delayedRange(R, F)(R src, F delayFor) => DelayedRange!R(src, delayFor);

/// A demo table: the cells plus the props describing them (title, footer, header
/// rule, per-column alignment). The CLI's glyph preset and width cap are merged
/// in afterwards.
struct DemoTable
{
    TableCells storage;
    TableProps props;

    const(Cell[][]) cells() const return scope @safe pure nothrow @nogc
        => storage[];
}

int main(string[] args)
{
    import std.algorithm.searching : canFind;
    import std.array : join;

    auto parsed = parseCli!CliParams(args, HelpInfo(
        "streaming-table",
        "Animated streaming drawTable demo (eager layout, lazy chunk emission)"));
    if (!parsed)
        return reportCliError(parsed.error);
    const cli = parsed.value;

    if (!["cell", "line", "race"].canFind(cli.mode))
    {
        stderr.writeln(`streaming-table: --mode must be "cell", "line", or "race", not "`,
            cli.mode, `"`);
        return 2;
    }
    if (!builtinPresetNames.canFind(cli.preset))
    {
        stderr.writeln("streaming-table: unknown --preset '", cli.preset,
            "' (available: ", builtinPresetNames.join(", "), ")");
        return 2;
    }
    if (!["fixed", "width"].canFind(cli.pace))
    {
        stderr.writeln(`streaming-table: --pace must be "fixed" or "width", not "`,
            cli.pace, `"`);
        return 2;
    }

    // The pause before a chunk appears: constant, or proportional to the visible
    // width the chunk reveals (constant columns/second — wide CJK cells take
    // proportionally longer, exercising the grapheme-width machinery).
    const delayMs = cli.delayMs;
    int delegate(string) delayFor = (string chunk) => delayMs;
    if (cli.pace == "width")
        delayFor = (string chunk) => cast(int) (delayMs * visibleWidth(chunk) / 10);

    auto table = cli.command.length
        ? commandTable(cli.command, cli.columns)
        : generatedFleet(cli.rows);
    table.props.glyphs = presetGlyphs(cli.preset);
    table.props.maxWidth = cli.maxWidth;

    if (cli.mode == "race")
    {
        runRace(table, cli.delayMs);
        return 0;
    }

    const streamed = cli.mode == "line"
        ? streamChunks(drawTableChunks!true(table.cells, table.props), delayFor)
        : streamChunks(drawTableChunks!false(table.cells, table.props), delayFor);

    if (cli.tee.length)
        teeAndCheck(cli.tee, table, streamed);

    return 0;
}

/// The dual-granularity race (`--mode race`): the same table streams twice in
/// one `LiveRegion` — the top pane pulls line-buffered chunks, the bottom pane
/// cell-buffered ones, one chunk from each per tick, so the coarser-grained
/// pane visibly finishes first while both end byte-identical. Piped output
/// skips the animation and prints both (identical) renders once.
void runRace(in DemoTable table, int delayMs)
{
    import std.string : splitLines;
    import sparkles.ui.components.live : stdoutLiveRegion;

    const lineLabel =
        styledText(i"{bold.cyan ── line-buffered (drawTableChunks!true) ──}");
    const cellLabel =
        styledText(i"{bold.magenta ── cell-buffered (drawTableChunks!false) ──}");

    auto region = stdoutLiveRegion();
    scope (exit) region.finish();

    if (!region.interactive)
    {
        write(lineLabel, "\n", drawTable(table.cells, table.props), "\n",
            cellLabel, "\n", drawTable(table.cells, table.props));
        return;
    }

    auto linePane = drawTableChunks!true(table.cells, table.props);
    auto cellPane = drawTableChunks!false(table.cells, table.props);
    string lineBuf, cellBuf;
    while (!linePane.empty || !cellPane.empty)
    {
        if (!linePane.empty)
        {
            lineBuf ~= linePane.front;
            linePane.popFront;
        }
        if (!cellPane.empty)
        {
            cellBuf ~= cellPane.front;
            cellPane.popFront;
        }
        region.update(
            [lineLabel] ~ lineBuf.splitLines ~ [""]
            ~ [cellLabel] ~ cellBuf.splitLines);
        Thread.sleep(dur!"msecs"(delayMs));
    }
}

/// Write each chunk as it is produced; the delay between chunks is the animation.
/// No trailing newline needed — table chunks carry their own line terminators.
/// Returns the accumulated bytes (for the `--tee` parity check).
string streamChunks(R)(R chunks, int delegate(string) delayFor)
{
    import std.array : appender;

    auto seen = appender!string;
    foreach (chunk; chunks.delayedRange(delayFor))
    {
        write(chunk);
        stdout.flush(); // show each chunk as it is produced, not at program exit
        seen ~= chunk;
    }
    return seen[];
}

/// Write the same table through the writer `drawTable` overload into `path`, then
/// check the file against the bytes the chunk stream produced — the emission
/// seams (chunk range and output-range writer) must agree byte-for-byte.
void teeAndCheck(string path, in DemoTable table, string streamed)
{
    import core.stdc.stdlib : exit;
    import std.file : readText;
    import std.stdio : File;

    {
        auto f = File(path, "w");
        auto w = f.lockingTextWriter;
        drawTable(w, table.cells, table.props);
    }
    const written = readText(path);
    if (written == streamed)
        stderr.writeln("streaming-table: tee: ", written.length, " bytes → ", path,
            " (byte-identical to the streamed output)");
    else
    {
        stderr.writeln("streaming-table: tee: PARITY MISMATCH — ", path,
            " differs from the streamed output");
        exit(1);
    }
}

/// The generated source: a fleet-status board exercising the layout features the
/// chunk stream must carry intact — ANSI-styled cells, CJK/emoji cell widths, a
/// heavy header rule, a decimal-aligned latency column, and a colspan summary row.
DemoTable generatedFleet(int rows)
{
    import std.conv : text;

    static immutable services =
        ["api", "web", "db", "cache", "queue", "auth", "search", "cdn"];
    static immutable regions =
        ["us-east-1", "eu-west-2", "日本 🇯🇵", "ap-south-1", "são-paulo"];
    static immutable latencies =
        ["12.4ms", "8.91ms", "102ms", "3.75ms", "56.2ms", "480ms", "7.125ms", "23.5ms"];

    enum Health { up, warn, down }
    static immutable Health[] healths = [
        Health.up, Health.up, Health.warn, Health.up,
        Health.down, Health.up, Health.warn, Health.up,
    ];

    static void writeStatus(W)(ref W w, Health h)
    {
        final switch (h)
        {
            case Health.up: return writeStyled(w, i"{green ✅ up}");
            case Health.warn: return writeStyled(w, i"{yellow ⚠ warn}");
            case Health.down: return writeStyled(w, i"{red ✗ down}");
        }
    }

    // Uniquifies wrapped-around service names: `api-2`.
    static void writeService(W)(ref W w, size_t i)
    {
        put(w, services[i % $]);
        if (i >= services.length)
            writeText(w, i"-$(i / services.length + 1)");
    }

    TableBuilder cells;
    cells.row.cell!writeStyled(i"{bold service}").cell!writeStyled(i"{bold region}")
        .cell!writeStyled(i"{bold p99}").cell!writeStyled(i"{bold status}");
    int[3] counts;
    foreach (i; 0 .. rows)
    {
        const health = healths[i % $];
        counts[health]++;
        cells.row.cell!writeService(i).cell(regions[i % $]).cell(latencies[i % $])
            .cell!writeStatus(health);
    }
    cells.row.cell!writeStyled(i"{dim $(counts[Health.up]) up · $(counts[Health.warn]) warn · $(counts[Health.down]) down}")
        .span(4).aligned(TextAlign.center);

    return DemoTable(cells.cells, TableProps(
        headerRows: 1,
        title: styledText(i"{bold Fleet status}"),
        footer: text(rows, " services"),
        columnAligns: [TextAlign.left, TextAlign.left, TextAlign.decimal, TextAlign.left],
    ));
}

/// The command source: run `cmd` in a shell and tabulate its stdout — each line
/// splits on whitespace runs; `maxColumns > 0` folds everything from field
/// `maxColumns - 1` onward into one last column (for `ps`-like output whose final
/// field contains spaces). The first line becomes the header row. Falls back to
/// the generated board when the command fails or prints nothing.
DemoTable commandTable(string cmd, int maxColumns)
{
    import std.algorithm.iteration : filter;
    import std.array : array, join, split;
    import std.conv : text;
    import std.string : strip;

    auto lines = runShell(cmd).filter!(l => l.strip.length).array;
    if (lines.length == 0)
        return generatedFleet(fleetDefaultRows);

    TableBuilder cells;
    foreach (line; lines)
    {
        auto fields = line.split; // split on whitespace runs
        if (maxColumns > 0 && fields.length > cast(size_t) maxColumns)
            fields = fields[0 .. maxColumns - 1] ~ fields[maxColumns - 1 .. $].join(" ");
        cells.row;
        foreach (field; fields)
            cells.cell(field); // ragged rows pad with blanks
    }
    return DemoTable(cells.cells, TableProps(
        headerRows: 1,
        title: cmd,
        footer: text(cells.rowCount - 1, " rows"),
    ));
}

/// Run a shell command and capture its stdout as lines (terminators stripped). On a
/// non-zero exit or a spawn failure, warn on stderr and return an empty array so the
/// caller can fall back to generated output.
string[] runShell(string cmd)
{
    import std.process : pipeShell, ProcessException, Redirect, wait;

    try
    {
        auto p = pipeShell(cmd, Redirect.stdout);
        string[] lines;
        foreach (line; p.stdout.byLineCopy)
            lines ~= line;
        if (wait(p.pid) == 0)
            return lines;
        stderr.writeln("streaming-table: command exited non-zero: ", cmd,
            "\n  Falling back to generated output.");
    }
    catch (ProcessException e)
        stderr.writeln("streaming-table: could not run command (", cmd, "): ", e.msg,
            "\n  Falling back to generated output.");
    return null;
}
