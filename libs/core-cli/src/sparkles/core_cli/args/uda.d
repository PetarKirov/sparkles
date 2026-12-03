module sparkles.core_cli.args.uda;

import std.traits : getUDAs, hasUDA;

public import sparkles.metadata : Description;

import sparkles.core_cli.help_formatting : Sections;

private struct NamedOnly {}

/// Algebraic normalization class for a CLI option under `canonicalizeArgv`.
enum FlagAlgebra : ubyte
{
    ordered,          /// Free monoid: preserve exact order and duplicates (default, sound fallback)
    commutative,      /// Commutative idempotent set: deduplicate and lexicographically sort
    lastWins,         /// Right-zero semigroup: retain only the final occurrence (per flag or overrideGroup)
    firstWinsOrdered, /// Left-absorptive ordered sequence: keep first occurrence in relative order (x·y·x ≡ x·y)
    ignored,          /// Omitted from canonical normal form
}

/// CLI flag syntax dialect for `ArgvSchema` tokenization.
enum FlagDialect : ubyte
{
    posix,          /// POSIX/GNU: `-a`, `-abc` clustering, `--long=val`, `--long val`
    singleDashLong, /// LLVM/DMD: multi-char single-dash flags (`-lib`, `-preview=in`), no short clustering
}

struct Command
{
    string name;
    string[] aliases;
    string description_;
    string shortDescription_;
    string usage_;
    string epilog_;
    Sections sections_;
    string[] sectionsToImport_;
    bool hidden_;
    string viewsRoot_;
    bool isDefault_;
    FlagDialect dialect_ = FlagDialect.posix;

    this(
        string name,
        NamedOnly _ = NamedOnly.init,
        string[] aliases = null,
        string shortDescription = null,
        string description = null,
        string usage = null,
        string epilog = null,
        Sections sections = Sections.init,
        string[] helpSections = null,
        bool hidden = false,
        string viewsRoot = null,
        bool isDefault = false,
        FlagDialect dialect = FlagDialect.posix,
    ) @safe
    {
        this.name = name;
        this.aliases = aliases.dup;
        this.shortDescription_ = shortDescription;
        this.description_ = description;
        this.usage_ = usage;
        this.epilog_ = epilog;
        this.sections_ = sections;
        this.sectionsToImport_ = helpSections.dup;
        this.hidden_ = hidden;
        this.viewsRoot_ = viewsRoot;
        this.isDefault_ = isDefault;
        this.dialect_ = dialect;
    }

    Command description(string text) @safe
    {
        auto result = this;
        result.description_ = text;
        return result;
    }

    Command shortDescription(string text) @safe
    {
        auto result = this;
        result.shortDescription_ = text;
        return result;
    }

    Command usage(string text) @safe
    {
        auto result = this;
        result.usage_ = text;
        return result;
    }

    Command epilog(string text) @safe
    {
        auto result = this;
        result.epilog_ = text;
        return result;
    }

    Command helpSections(string[] sectionFileNamesToImport...) @safe
    {
        auto result = this;
        result.sectionsToImport_ ~= sectionFileNamesToImport.dup;
        return result;
    }

    Command hidden(bool value = true) @safe
    {
        auto result = this;
        result.hidden_ = value;
        return result;
    }

    /// Override the views root used to resolve string-imported help texts
    /// (defaults to the root command's `name`).
    Command viewsRoot(string root) @safe
    {
        auto result = this;
        result.viewsRoot_ = root;
        return result;
    }

    Command makeDefault(bool value = true) @safe
    {
        auto result = this;
        result.isDefault_ = value;
        return result;
    }
}

@("args.Command.namedArguments")
@safe
unittest
{
    Sections sections;
    sections["notes"] = ["Inline section"];

    auto info = Command(
        "git",
        aliases: ["g"],
        shortDescription: "Distributed version control system",
        description: "Track source history",
        usage: "git <command>",
        epilog: "See also git help.",
        helpSections: ["description", "examples"],
        sections: sections,
        hidden: true,
        viewsRoot: "git-cli",
        isDefault: true,
    );

    assert(info.name == "git");
    assert(info.aliases == ["g"]);
    assert(info.shortDescription_ == "Distributed version control system");
    assert(info.description_ == "Track source history");
    assert(info.usage_ == "git <command>");
    assert(info.epilog_ == "See also git help.");
    assert(info.sectionsToImport_ == ["description", "examples"]);
    assert(info.sections_ == sections);
    assert(info.hidden_);
    assert(info.viewsRoot_ == "git-cli");
    assert(info.isDefault_);
}

struct Option
{
    string aliases;
    string description_;
    string placeholder_;
    bool required_;
    bool hidden_;
    bool counter_;
    string[] allowedValues_;
    /// The environment variable the option falls back to when the command
    /// line leaves it out; `--help` names it.
    string envFallback_;
    /// Algebraic normalization class for `canonicalizeArgv`.
    FlagAlgebra algebra_ = FlagAlgebra.ordered;
    /// Shared mutual-exclusion group for `FlagAlgebra.lastWins` (e.g. `"optLevel"`).
    string overrideGroup_;
    /// Whether this option accepts a value attached directly with no separator (e.g. `-Ipath`, `-L-Ldir`).
    bool prefixAttached_;
    /// Canonical separator emitted between flag name and value (`"="`, `" "`, or `""`).
    string valueSeparator_ = "=";

    this(
        string aliases,
        NamedOnly _ = NamedOnly.init,
        string description = null,
        string placeholder = null,
        bool required = false,
        bool hidden = false,
        bool counter = false,
        string[] allowedValues = null,
        string envFallback = null,
        FlagAlgebra algebra = FlagAlgebra.ordered,
        string overrideGroup = null,
        bool prefixAttached = false,
        string valueSeparator = "=",
    ) @safe
    {
        this.aliases = aliases;
        this.description_ = description;
        this.placeholder_ = placeholder;
        this.required_ = required;
        this.hidden_ = hidden;
        this.counter_ = counter;
        this.allowedValues_ = allowedValues.dup;
        this.envFallback_ = envFallback;
        this.algebra_ = algebra;
        this.overrideGroup_ = overrideGroup;
        this.prefixAttached_ = prefixAttached;
        this.valueSeparator_ = valueSeparator;
    }

    Option description(string text) @safe
    {
        auto result = this;
        result.description_ = text;
        return result;
    }

    Option placeholder(string text) @safe
    {
        auto result = this;
        result.placeholder_ = text;
        return result;
    }

    Option required(bool value = true) @safe
    {
        auto result = this;
        result.required_ = value;
        return result;
    }

    Option hidden(bool value = true) @safe
    {
        auto result = this;
        result.hidden_ = value;
        return result;
    }

    Option counter(bool value = true) @safe
    {
        auto result = this;
        result.counter_ = value;
        return result;
    }

    Option allowedValues(string[] values...) @safe
    {
        auto result = this;
        result.allowedValues_ = values.dup;
        return result;
    }

    /**
    Read the option from the environment variable `name` when the command
    line leaves it out. The value parses as `--option=VALUE` would; an empty
    variable counts as unset.
    */
    Option envFallback(string name) @safe
    {
        auto result = this;
        result.envFallback_ = name;
        return result;
    }
}

@("args.Option.namedArguments")
@safe
unittest
{
    auto info = Option(
        "L|log-level",
        description: "Set the log level.",
        placeholder: "LEVEL",
        required: true,
        hidden: true,
        counter: true,
        allowedValues: ["trace", "info"],
        envFallback: "TOOL_LOG_LEVEL",
    );

    assert(info.aliases == "L|log-level");
    assert(info.description_ == "Set the log level.");
    assert(info.placeholder_ == "LEVEL");
    assert(info.required_);
    assert(info.hidden_);
    assert(info.counter_);
    assert(info.allowedValues_ == ["trace", "info"]);
    assert(info.envFallback_ == "TOOL_LOG_LEVEL");
    assert(Option("cache-dir").envFallback("XDG_CACHE_HOME").envFallback_ == "XDG_CACHE_HOME");
}

struct Argument
{
    size_t position = size_t.max;
    string placeholder_;
    string description_;
    bool optional_;
    bool hidden_;
    /// After this argument's first token, option parsing stops and the
    /// remainder of argv is copied verbatim. A known subcommand still wins.
    bool rest_;

    this(
        string placeholder,
        NamedOnly _ = NamedOnly.init,
        string description = null,
        bool optional = false,
        bool hidden = false,
        size_t position = size_t.max,
        bool rest = false,
    ) @safe
    {
        this.placeholder_ = placeholder;
        this.description_ = description;
        this.optional_ = optional;
        this.hidden_ = hidden;
        this.position = position;
        this.rest_ = rest;
    }

    this(
        size_t position,
        NamedOnly _ = NamedOnly.init,
        string placeholder = null,
        string description = null,
        bool optional = false,
        bool hidden = false,
        bool rest = false,
    ) @safe
    {
        this.position = position;
        this.placeholder_ = placeholder;
        this.description_ = description;
        this.optional_ = optional;
        this.hidden_ = hidden;
        this.rest_ = rest;
    }

    Argument description(string text) @safe
    {
        auto result = this;
        result.description_ = text;
        return result;
    }

    Argument optional(bool value = true) @safe
    {
        auto result = this;
        result.optional_ = value;
        return result;
    }

    Argument hidden(bool value = true) @safe
    {
        auto result = this;
        result.hidden_ = value;
        return result;
    }

    /// The remainder of argv, verbatim, once this argument takes a token.
    Argument rest(bool value = true) @safe
    {
        auto result = this;
        result.rest_ = value;
        return result;
    }
}

@("args.Argument.namedArguments")
@safe
unittest
{
    auto byPlaceholder = Argument(
        "path",
        description: "Path to inspect.",
        optional: true,
        hidden: true,
        position: 2,
    );

    assert(byPlaceholder.placeholder_ == "path");
    assert(byPlaceholder.description_ == "Path to inspect.");
    assert(byPlaceholder.optional_);
    assert(byPlaceholder.hidden_);
    assert(byPlaceholder.position == 2);

    auto byPosition = Argument(
        0,
        placeholder: "source",
        description: "Source path.",
        optional: true,
        hidden: true,
    );

    assert(byPosition.position == 0);
    assert(byPosition.placeholder_ == "source");
    assert(byPosition.description_ == "Source path.");
    assert(byPosition.optional_);
    assert(byPosition.hidden_);

    auto withRest = Argument("command", optional: true, rest: true);
    assert(withRest.optional_);
    assert(withRest.rest_);
    assert(Argument("command").rest().rest_);
}

struct Subcommands {}

struct SubCommandRegistration(T)
{
    alias command = T;
}

struct SubCommandRegistrationWithHandler(T, alias handler_)
{
    alias command = T;
    alias handler = handler_;
}

string identifierSafe(string value) @safe pure nothrow
{
    string result;
    foreach (c; value)
    {
        immutable isLower = c >= 'a' && c <= 'z';
        immutable isUpper = c >= 'A' && c <= 'Z';
        immutable isDigit = c >= '0' && c <= '9';
        result ~= (isLower || isUpper || isDigit) ? c : '_';
    }
    return result;
}

mixin template addSubCommand(T)
{
    import sparkles.core_cli.args.uda : identifierSafe;

    enum fieldName = "__sparklesSubCommand_" ~ identifierSafe(T.mangleof);
    mixin("private import sparkles.core_cli.args.uda : SubCommandRegistration; "
        ~ "private SubCommandRegistration!T "
        ~ fieldName
        ~ ";");
}

mixin template addSubCommand(T, alias handler)
{
    import sparkles.core_cli.args.uda : identifierSafe;

    enum fieldName = "__sparklesSubCommand_" ~ identifierSafe(T.mangleof);
    mixin("private import sparkles.core_cli.args.uda : SubCommandRegistrationWithHandler; "
        ~ "private SubCommandRegistrationWithHandler!(T, handler) "
        ~ fieldName
        ~ ";");
}

/**
UDA to flatten a nested struct of CLI options into the parent command struct.

When a struct field is annotated with `@Flatten`, its fields participate in
option parsing, short-option bundling, positional argument assignment, and
validation as if they were declared directly on the enclosing command.

Params:
    groupHeading = Optional heading used to group the flattened options in `--help` output.
        If `null`, options appear under the main `OPTIONS` section.
    prefix = Optional prefix prepended to long option names (e.g., `"diff-"` maps `layout` to `--diff-layout`).
*/
struct Flatten
{
    string groupHeading = null;
    string prefix = null;

    this(string groupHeading, string prefix = null) @safe pure nothrow @nogc
    {
        this.groupHeading = groupHeading;
        this.prefix = prefix;
    }
}

/// Eponymous template checking whether a symbol has the `@Flatten` UDA.
enum bool hasFlatten(alias symbol) = hasUDA!(symbol, Flatten);

/// Extracts the `Flatten` UDA configuration from a symbol.
template getFlatten(alias symbol)
{
    static if (!hasFlatten!symbol)
        enum Flatten getFlatten = Flatten.init;
    else
    {
        alias UDAs = getUDAs!(symbol, Flatten);
        static if (is(UDAs[0] == Flatten))
            enum Flatten getFlatten = Flatten();
        else
            enum Flatten getFlatten = UDAs[0];
    }
}
