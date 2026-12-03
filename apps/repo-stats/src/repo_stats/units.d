/**
Domain quantity types for `repo-stats`, following `docs/research/units-of-measure`
(`quantity-unit-in-type.d` + `quantity-erasure.d`): unit-in-type storage with
erased `ulong` layout and DbI `dqlUnitTable` for parse-time conversion in
`sparkles:dql`.
*/
module repo_stats.units;

import sparkles.base.expected : Expected, ok;

@safe:

/// Duck-typed unit entry read by `sparkles:dql`'s schema collector (no import
/// of `sparkles.dql` required by domain types).
struct UnitScale
{
    string symbol;
    ulong num = 1;
    ulong den = 1;
}

/**
Erased information-size quantity storing raw counts in units of `unitScaleBytes`
(e.g. `1` for bytes, `1024` for KiB).

`sparkles:reflection`'s value-like wrapper rule reads `value` directly;
`sparkles:dql` reads `dqlUnitTable` to scale literals like `1MiB` or `500KB`
into `unitScaleBytes` at query parse time.
*/
struct DataSize(ulong unitScaleBytes = 1)
if (unitScaleBytes > 0)
{
    private ulong raw_;

    this(ulong raw) @safe pure nothrow @nogc
    {
        raw_ = raw;
    }

    /// Raw value in this type's stored unit.
    @property ulong value() const @safe pure nothrow @nogc => raw_;

    /// Total bytes represented by this value.
    ulong toBytes() const @safe pure nothrow @nogc => raw_ * unitScaleBytes;

    int opCmp(const DataSize rhs) const @safe pure nothrow @nogc
        => raw_ < rhs.raw_ ? -1 : raw_ > rhs.raw_ ? 1 : 0;

    bool opEquals(const DataSize rhs) const @safe pure nothrow @nogc
        => raw_ == rhs.raw_;

    static immutable UnitScale[] dqlUnitTable = [
        UnitScale("B",   1UL,                 unitScaleBytes),
        UnitScale("KiB", 1024UL,              unitScaleBytes),
        UnitScale("MiB", 1024UL ^^ 2,         unitScaleBytes),
        UnitScale("GiB", 1024UL ^^ 3,         unitScaleBytes),
        UnitScale("TiB", 1024UL ^^ 4,         unitScaleBytes),
        UnitScale("KB",  1_000UL,             unitScaleBytes),
        UnitScale("kB",  1_000UL,             unitScaleBytes),
        UnitScale("MB",  1_000_000UL,         unitScaleBytes),
        UnitScale("GB",  1_000_000_000UL,     unitScaleBytes),
        UnitScale("TB",  1_000_000_000_000UL, unitScaleBytes),
    ];
}

/// Information size stored in bytes (`codeBytes`).
alias ByteSize = DataSize!1;

/// Information size stored in kibibytes (`diskUsageKB`).
alias KibibyteSize = DataSize!1024;

static assert(ByteSize.sizeof == ulong.sizeof, "ByteSize must be zero-cost erased");
static assert(KibibyteSize.sizeof == ulong.sizeof, "KibibyteSize must be zero-cost erased");

/// `sparkles:wired` adapter encoding `DataSize!N` transparently as a JSON integer.
struct DataSizeAdapter
{
    static ulong toWire(F, T)(const T v) @safe pure nothrow @nogc => v.value;
    static Expected!(T, string) fromWire(F, T)(ulong raw) @safe pure nothrow @nogc
        => ok!string(T(raw));
}
