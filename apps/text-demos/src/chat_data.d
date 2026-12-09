/**
The Markdown chat's thread (pretext `pages/demos/markdown-chat.data.ts`):
44 hand-written seed messages, then generated ones that take the shape and
Markdown features of a seed and fill it with corpus prose, deterministic
from one seed. The message three from the end is a fixed right-to-left
Arabic answer.

The generator is pretext's, step for step (mulberry32, the same draws in
the same order), so a thread of any length is pretext's thread over the
same corpora. The corpora are smaller here: the first sentences and runs
pretext's own filters keep from each text (`assets/markdown-chat/`,
extracted once by those filters; see `NOTICE.md`), so the prose repeats
sooner but every shape and frequency is the same.
*/
module chat_data;

import std.array : join, split;
import std.ascii : isLower, toLower, toUpper;
import std.conv : to;
import std.string : lineSplitter;

@safe:

/// Who wrote a message.
enum Role : ubyte { assistant, user }

/// A message: its author and its Markdown source.
struct ChatSpec
{
    Role role;
    string markdown;
}

private ChatSpec message(Role role, string[] lines...) => ChatSpec(role, lines.join("\n"));

private alias U = Role.user, A = Role.assistant;

// The seed messages: pretext's, verbatim (MIT, see NOTICE.md).
private immutable ChatSpec[] baseSpecs = [
    message(U,
        "Can we treat the rich-text inline flow helper (`rich-inline`) as a real primitive, or is it only good for one tiny demo?",
        "",
        "I mostly care about:",
        "- exact bubble heights",
        "- virtualization without DOM reads",
        "- markdown-ish inline styling"),
    message(A,
        "Short answer: **yes, inside a bounded corridor**.",
        "",
        "It already handles rich-text inline flow, `code`, and links like [Pretext](https://github.com/chenglou/pretext), while keeping pills and badges atomic. The real pressure starts once a chat bubble stops being one paragraph."),
    message(U,
        "Right. My side is usually short, but your side has the weird stuff: Beijing 北京, Arabic مرحبا, emoji 👩‍🚀, and long URLs like https://example.com/reports/q3?lang=ar&mode=full"),
    message(A,
        "### What a chat renderer actually needs",
        "",
        "1. Parse markdown somewhere else.",
        "2. Normalize it into blocks and inline runs.",
        "3. Use the rich-text inline flow helper (`rich-inline`) for paragraph-ish content.",
        "4. Use the `pre-wrap` path for fenced code."),
    message(U,
        "Then let’s stress it with **real markdown**: ***nested emphasis***, ~~deletions~~, `inline code`, [links](https://openai.com/), and a couple messages that are obviously richer on the AI side than on mine."),
    message(A,
        "> If we know the exact height in advance, then virtualization is no longer guesswork.",
        ">",
        "> It becomes geometry.",
        "",
        "That is the whole reason to keep the primitive low-level and composable."),
    message(U,
        "Okay, but the design matters too. The left side should feel lighter and more editorial, while my side can stay bubble-y."),
    message(A,
        "```ts",
        "const conversation = layoutConversation(preparedMessages, width)",
        "const visible = findVisibleRange(conversation, scrollTop, viewportHeight, bannerHeight)",
        "for (let index = visible.start; index < visible.end; index++) {",
        "  const message = layoutMessage(preparedMessages[index], width)",
        "  renderMessage(message, bannerHeight + conversation.tops[index], conversation.heights[index])",
        "}",
        "```"),
    message(U,
        "I also want code fences, quotes, and lists to show up often enough that the 10k-thread run actually teaches us something."),
    message(A,
        "That part is important.",
        "",
        "- paragraph layout is one leaf",
        "- code fences are another leaf",
        "- the chat message is the block-level container above both",
        "",
        "The assistant side is the real stress test because it keeps hitting headings, bullets, quotes, code fences, and occasional long explanations."),
    message(U,
        "Try a checklist too. A product chat is full of little status updates."),
    message(A,
        "Current polish pass:",
        "",
        "- lighter body copy is in",
        "- the assistant lane is bubble-less",
        "- exact height prediction is wired up",
        "- mobile screenshot smoke tests still remain"),
    message(U,
        "Can we keep top-level bullets flush? I do not want them shoved way in from the left like an old email client."),
    message(A,
        "Yes. The top-level list should read almost like paragraph rhythm with markers, not like a nested document outline.",
        "",
        "Nested lists can still step in when they actually nest."),
    message(U,
        "I want a structured status block too. It does not need table syntax if we are not really rendering tables here."),
    message(A,
        "```yaml",
        "paragraph_leaf: rich-text-inline-flow",
        "code_leaf: pre-wrap",
        "quote_wrapper: block shell",
        "virtualization: exact-height-first",
        "```"),
    message(U,
        "What about images or chips? Even if they are fake, I want to know the primitive can hold an atomic thing."),
    message(A,
        "It can. Something like ![diagram](https://example.com/mock-wireframe.png) behaves more like an inline chip than a splittable word, which is exactly the right stress case."),
    message(U,
        "Throw in a messy status message too: deploys, timestamps, a ticket number, and maybe one escaped quote like \\\"ship it\\\"."),
    message(A,
        "Status snapshot:",
        "",
        "- deploy window 7:00-9:00",
        "- owner `RICH-431`",
        "- locale mix `24×7` and `२४×७`",
        "- comment: \\\"ship it\\\" after the Safari check"),
    message(U,
        "I still think the width negotiation matters more than the parser. If widths are wrong, everything feels fake."),
    message(A,
        "Agreed. The parser is just an upstream producer.",
        "",
        "The hard contract is: once width and fonts are known, the layout layer should answer height exactly enough that virtualization never has to ask the DOM for help."),
    message(U,
        "Give me one answer that feels more structured, almost like a mini design review."),
    message(A,
        "## Design review",
        "",
        "The strongest signal so far is that **assistant messages want a different presentation contract from user messages**. The human side reads well as compact bubbles. The assistant side reads better as content on a surface with room to breathe.",
        "",
        "That split also maps nicely to the measurement model because user messages are usually short and AI responses are much more likely to hit rich block transitions."),
    message(U,
        "And one answer that feels operational, like we are handing this to another engineer."),
    message(A,
        "```json",
        "{",
        "  \"parser\": \"marked\",",
        "  \"paragraphLeaf\": \"rich-text-inline-flow\",",
        "  \"codeLeaf\": \"pre-wrap\",",
        "  \"virtualization\": \"exact-height-first\",",
        "  \"openRisk\": \"long-scroll-device-smoke\"",
        "}",
        "```"),
    message(U,
        "We should probably include a short answer too, otherwise every assistant message looks essay-shaped."),
    message(A,
        "Yep. Short answers are a useful canary because they should not inherit giant block spacing or overbuilt chrome."),
    message(U,
        "Try a message with HTML-ish content too. Not because we love it, just because users paste odd things."),
    message(A,
        "<aside>Escaped HTML still needs a stable fallback path.</aside>",
        "",
        "If it comes through as a block token, we can still route it through a plain-text or code-like presentation instead of pretending we have a full browser renderer."),
    message(U,
        "I also want more than one quote style in the loop. Otherwise we are tuning for a single canned example."),
    message(A,
        "> The nice version of exact measurement is smooth scrolling.",
        ">",
        "> The brutal version is that every wrong guess accumulates.",
        "",
        "> In a 10k thread, accumulation is the enemy."),
    message(U,
        "Can you make one answer about search or citations? AI chats have that vibe a lot now."),
    message(A,
        "Sure. A citation-heavy answer is mostly the same inline problem with a little more link density:",
        "",
        "- [spec note](https://example.com/spec)",
        "- [issue thread](https://example.com/issues/431)",
        "- [benchmark doc](https://example.com/benchmarks)"),
    message(U,
        "Maybe a message that mixes scripts more aggressively: English, 日本語, العربية, and a little emoji."),
    message(A,
        "Mixed-script sample: English for the framing, 日本語 for compact line breaks, العربية for punctuation clusters, and emoji like 🧪📐 to keep the grapheme path honest."),
    message(U,
        "I want at least one answer that uses nested bullets so we can see whether the second level still reads okay."),
    message(A,
        "Things to watch:",
        "",
        "- top-level bullets should feel close to body text",
        "- nested bullets can indent, but only when they truly nest",
        "  - this second level should not explode the width math",
        "  - the marker still needs a clean left gutter",
        "- quotes and code fences should tuck closer to the lead-in paragraph"),
    message(U,
        "Can we include a very plain human message too? Real threads have those."),
    message(A,
        "Absolutely."),
    message(U,
        "cool. also make sure the scroll still feels stable when widths change"),
    message(A,
        "That is one of the better parts of the demo right now: width changes recompute every height and re-render only the visible window."),
    message(U,
        "One last thing: mention the hypothesis space. I still care a lot about not painting ourselves into a corner."),
    message(A,
        "The good version of this alpha API is not “we solved rich text.” It is “we found a low-level paragraph leaf that keeps the hypothesis space open for a richer block model above it.”"),
];

// An Arabic answer with an English name and a number inside its paragraph, a
// list and a quote: the chat paints each from the right.
private immutable ChatSpec rightToLeftMessage = message(A,
    "ملخص سريع للفريق: تضم هذه المحادثة 10,000 رسالة، ويحسب Pretext ارتفاع كل رسالة منها قبل أن تظهر على الشاشة، فلا يحتاج التمرير إلى قياس أي شيء من الصفحة.",
    "",
    "- تُقاس النصوص مرة واحدة عند تحضير الرسائل.",
    "- يُعاد حساب الارتفاعات كلما تغيّر العرض.",
    "- لا تُرسم إلا الرسائل الظاهرة على الشاشة.",
    "",
    "> إذا عرفنا الارتفاع الدقيق مسبقًا، لم يعد التمرير الافتراضي تخمينًا، بل صار هندسة.");

private enum generatorSeed = 20_260_404;
/// There are 22 seeds of each role; each is one weight.
private enum shapesPerRole = 22;

private immutable string[] emoji = ["👩‍🚀", "🧪📐", "👩‍💻", "👨🏽‍🔬", "👨‍👩‍👧‍👦", "✅", "🚀"];

// One entry per line, as pretext's filters (collectEnglishSentences,
// collectScriptRuns) leave them.
private string[] corpus(string text)()
{
    string[] lines;
    foreach (l; text.lineSplitter)
        if (l.length)
            lines ~= l;
    return lines;
}

private immutable string[] englishSentences = corpus!(import("markdown-chat/en.txt"));
private immutable string[] seedSentences = corpus!(import("markdown-chat/seed-sentences.txt"));
private immutable string[] chineseRuns = corpus!(import("markdown-chat/zh.txt"));
private immutable string[] arabicRuns = corpus!(import("markdown-chat/ar.txt"));
private immutable string[] hindiRuns = corpus!(import("markdown-chat/hi.txt"));

// What the generator derives from the corpora on every draw in pretext,
// derived once: each English sentence's words lowercased and stripped to
// a–z (empty or short ones kept, so indices match), each run's words, each
// Chinese run's scalars.
private immutable string[][] englishWordTable;
private immutable string[][] arabicWordTable, hindiWordTable;
private immutable dstring[] chineseScalars;

shared static this() @system // casts the tables it builds to immutable
{
    string[][] en;
    foreach (sentence; englishSentences)
    {
        string[] words;
        foreach (part; sentence.split(" "))
        {
            // toLowerCase().replace(/[^a-z]/g, ''): non-ASCII letters drop either way.
            char[] word;
            foreach (char c; part)
            {
                const l = toLower(c);
                if (l >= 'a' && l <= 'z')
                    word ~= l;
            }
            words ~= word.idup;
        }
        en ~= words;
    }
    englishWordTable = cast(immutable) en;
    string[][] split2(in string[] runs)
    {
        string[][] t;
        foreach (r; runs)
            t ~= r.split(" ");
        return t;
    }
    arabicWordTable = cast(immutable) split2(arabicRuns);
    hindiWordTable = cast(immutable) split2(hindiRuns);
    dstring[] zh;
    foreach (r; chineseRuns)
        zh ~= r.to!dstring;
    chineseScalars = cast(immutable) zh;
}

/// mulberry32, as pretext seeds it: doubles in [0, 1), bit for bit JavaScript's.
struct Mulberry32
{
    uint state;

    @safe pure nothrow @nogc:

    /// The next draw.
    double next()
    {
        state += 0x6D2B79F5;
        uint t = state;
        t = (t ^ (t >> 15)) * (t | 1);
        t ^= t + (t ^ (t >> 7)) * (t | 61);
        return (t ^ (t >> 14)) / 4_294_967_296.0;
    }

    /// `Math.floor(next() * n)`.
    size_t below(size_t n) => cast(size_t) (next() * n);

    /// An integer in `[min, max]`.
    int between(int min, int max) => min + cast(int) (next() * (max - min + 1));
}

///
@("chatData.mulberry32.matchesJavaScript")
@safe pure nothrow @nogc unittest
{
    auto r = Mulberry32(generatorSeed);
    // node: createRandom(20260404) → three draws
    assert(r.next() == 0.9780614685732871);
    assert(r.next() == 0.21363059733994305);
    assert(r.next() == 0.49817497888579965);
}

/**
The thread of `count` messages (at least 3): the seeds, then generated
messages alternating user and assistant, with the right-to-left message
third from the end. Pretext's `createMarkdownChatSpecs`.
*/
ChatSpec[] createChatSpecs(size_t count)
in (count >= 3)
{
    auto random = Mulberry32(generatorSeed);
    auto specs = new ChatSpec[](0);
    specs.reserve(count);
    bool[string] seen;
    foreach (i; 0 .. count < baseSpecs.length ? count : baseSpecs.length)
    {
        specs ~= baseSpecs[i];
        seen[baseSpecs[i].markdown] = true;
    }
    while (specs.length < count)
    {
        const role = specs.length % 2 == 0 ? Role.user : Role.assistant;
        // The shape is picked once, so retrying a duplicate keeps the seed weights.
        const shape = cast(int) random.below(shapesPerRole);
        string markdown;
        do
            markdown = role == Role.user ? userMarkdown(random, shape) : assistantMarkdown(random, shape);
        while (markdown in seen);
        seen[markdown] = true;
        specs ~= ChatSpec(role, markdown);
    }
    specs[count - 3] = rightToLeftMessage;
    return specs;
}

// Weights follow the 22 user seeds: 17 plain paragraphs, then one each of a
// list, a URL with mixed scripts, rich marks, escaped quotes and mixed scripts.
private string userMarkdown(ref Mulberry32 r, int shape)
{
    switch (shape)
    {
    case 0:
        return lines(insertWords(r, sentence(r), "(`" ~ identifier(r) ~ "`)"),
            "",
            capitalize(phrase(r, 2, 4)) ~ ":",
            "- " ~ phrase(r, 2, 5),
            "- " ~ phrase(r, 2, 5),
            "- " ~ phrase(r, 2, 5));
    case 1:
        return sentence(r) ~ " " ~ capitalize(phrase(r, 1, 2)) ~ " " ~ chinesePhrase(r) ~ ", " ~ phrase(r, 1, 2)
            ~ " " ~ scriptPhrase(r, arabicWordTable, 2) ~ ", " ~ pick(r, emoji) ~ ", and " ~ phrase(r, 2, 3)
            ~ " https://example.com/" ~ slug(r) ~ "?lang=ar&mode=full";
    case 2:
        return insertWords(r, sentence(r),
            "**" ~ phrase(r, 1, 2) ~ "**, ***" ~ phrase(r, 1, 2) ~ "***, ~~" ~ phrase(r, 1, 2) ~ "~~, `"
            ~ identifier(r) ~ "`, [" ~ phrase(r, 1, 2) ~ "](https://example.com/" ~ slug(r) ~ ")");
    case 3:
        return insertWords(r, sentence(r), "\\\"" ~ phrase(r, 2, 3) ~ "\\\"");
    case 4:
        return insertWords(r, sentence(r),
            phrase(r, 1, 2) ~ ", " ~ chinesePhrase(r) ~ ", " ~ scriptPhrase(r, arabicWordTable, 2) ~ ",");
    default:
        return paragraph(r, r.between(1, 2));
    }
}

// Weights follow the 22 assistant seeds: 4 short answers, then the richer
// shapes in the proportions the seeds use them.
private string assistantMarkdown(ref Mulberry32 r, int shape)
{
    switch (shape)
    {
    case 0:
        {
            const text = insertWords(r, paragraph(r, r.between(1, 2)),
                chinesePhrase(r) ~ ", " ~ scriptPhrase(r, arabicWordTable, 3));
            return insertWords(r, text, pick(r, emoji));
        }
    case 1:
    case 2:
        return lines(paragraph(r, 2), "", paragraph(r, 2));
    case 3:
        return lines(insertWords(r, paragraph(r, 1), "**" ~ phrase(r, 2, 5) ~ "**"),
            "",
            insertWords(r, insertWords(r, paragraph(r, 2), "`" ~ identifier(r) ~ "`"),
                "[" ~ phrase(r, 1, 2) ~ "](https://example.com/" ~ slug(r) ~ ")"));
    case 4:
        return lines("### " ~ capitalize(phrase(r, 3, 6)),
            "",
            "1. " ~ capitalize(phrase(r, 3, 7)) ~ ".",
            "2. " ~ capitalize(phrase(r, 3, 7)) ~ " `" ~ identifier(r) ~ "`.",
            "3. " ~ capitalize(phrase(r, 3, 7)) ~ ".",
            "4. " ~ capitalize(phrase(r, 2, 5)) ~ " `" ~ identifier(r) ~ "`.");
    case 5:
        return lines("> " ~ sentence(r), ">", "> " ~ sentence(r), "", paragraph(r, 1));
    case 6:
        return lines("> " ~ sentence(r), ">", "> " ~ sentence(r), "", "> " ~ sentence(r));
    case 7:
        {
            string[] code = ["```ts"];
            for (int i = r.between(2, 4); i > 0; --i)
                code ~= "const " ~ identifier(r) ~ " = " ~ identifier(r) ~ "(" ~ identifier(r) ~ ", "
                    ~ identifier(r) ~ ")";
            return lines(code ~ "```");
        }
    case 8:
        {
            string[] code = ["```yaml"];
            for (int i = r.between(3, 5); i > 0; --i)
                code ~= englishWords(r, 2).join("_") ~ ": " ~ phrase(r, 1, 4);
            return lines(code ~ "```");
        }
    case 9:
        {
            string[] code = ["```json", "{"];
            const fields = r.between(3, 5);
            foreach (i; 0 .. fields)
                code ~= "  \"" ~ identifier(r) ~ "\": \"" ~ phrase(r, 1, 4) ~ "\"" ~ (i == fields - 1 ? "" : ",");
            return lines(code ~ "}" ~ "```");
        }
    case 10:
        return lines([paragraph(r, 1), ""] ~ bulletItems(r, 3) ~ ["", paragraph(r, 1)]);
    case 11:
        return lines([paragraph(r, 1), ""] ~ bulletItems(r, 4));
    case 12:
        {
            const hour = r.between(6, 10);
            const days = r.between(2, 7);
            return lines(capitalize(phrase(r, 1, 3)) ~ ":",
                "",
                "- " ~ phrase(r, 2, 3) ~ " " ~ hour.to!string ~ ":00-" ~ (hour + 2).to!string ~ ":00",
                "- " ~ phrase(r, 1, 2) ~ " `RICH-" ~ r.between(100, 999).to!string ~ "`",
                "- " ~ phrase(r, 2, 3) ~ " `24×" ~ days.to!string ~ "` and `" ~ devanagariDigits(24) ~ "×"
                    ~ devanagariDigits(days) ~ "`",
                "- " ~ phrase(r, 1, 2) ~ ": \\\"" ~ phrase(r, 2, 3) ~ "\\\" " ~ scriptPhrase(r, hindiWordTable, 3));
        }
    case 13:
        return lines(paragraph(r, 1),
            "",
            "- [" ~ phrase(r, 2, 3) ~ "](https://example.com/" ~ slug(r) ~ ")",
            "- [" ~ phrase(r, 2, 3) ~ "](https://example.com/" ~ slug(r) ~ ")",
            "- [" ~ phrase(r, 2, 3) ~ "](https://example.com/" ~ slug(r) ~ ")");
    case 14:
        return insertWords(r, paragraph(r, r.between(1, 2)),
            "![" ~ phrase(r, 1, 2) ~ "](https://example.com/" ~ slug(r) ~ ".png)");
    case 15:
        return lines("## " ~ capitalize(phrase(r, 2, 4)),
            "",
            insertWords(r, paragraph(r, 2), "**" ~ phrase(r, 3, 8) ~ "**"),
            "",
            paragraph(r, 2));
    case 16:
        return lines("<aside>" ~ sentence(r) ~ "</aside>", "", paragraph(r, r.between(1, 2)));
    case 17:
        return lines(capitalize(phrase(r, 2, 4)) ~ ":",
            "",
            "- " ~ phrase(r, 4, 9),
            "- " ~ phrase(r, 4, 9),
            "  - " ~ phrase(r, 4, 9),
            "  - " ~ phrase(r, 4, 9),
            "- " ~ phrase(r, 4, 9));
    default:
        return paragraph(r, r.between(1, 2));
    }
}

private string[] bulletItems(ref Mulberry32 r, int count)
{
    string[] items;
    foreach (_; 0 .. count)
        items ~= "- " ~ phrase(r, 3, 9);
    return items;
}

private string lines(string[] parts...) => parts.join("\n");

private string paragraph(ref Mulberry32 r, int sentences)
{
    string[] s;
    foreach (_; 0 .. sentences)
        s ~= sentence(r);
    return s.join(" ");
}

// Mostly novel prose, with some of the seeds' own chat sentences.
private string sentence(ref Mulberry32 r)
{
    const fromSeeds = r.next() < 0.35;
    return pick(r, fromSeeds ? seedSentences : englishSentences);
}

private string phrase(ref Mulberry32 r, int minWords, int maxWords)
    => englishWords(r, r.between(minWords, maxWords)).join(" ");

private string identifier(ref Mulberry32 r)
{
    const w = englishWords(r, 2);
    return w[0] ~ capitalize(w[1]);
}

private string slug(ref Mulberry32 r) => englishWords(r, r.between(1, 3)).join("-");

private string[] englishWords(ref Mulberry32 r, int count)
{
    string[] words;
    while (words.length < count)
    {
        const parts = pick(r, englishWordTable);
        for (size_t i = r.below(parts.length); i < parts.length && words.length < count; ++i)
            if (parts[i].length >= 3)
                words ~= parts[i];
    }
    return words;
}

private string chinesePhrase(ref Mulberry32 r)
{
    const chars = pick(r, chineseScalars);
    const length = r.between(2, chars.length < 4 ? cast(int) chars.length : 4);
    const start = r.below(chars.length - length + 1);
    return chars[start .. start + length].to!string;
}

private string scriptPhrase(ref Mulberry32 r, in string[][] runs, int maxWords)
{
    const words = pick(r, runs);
    const count = r.between(1, maxWords < words.length ? maxWords : cast(int) words.length);
    const start = r.below(words.length - count + 1);
    return words[start .. start + count].join(" ");
}

private string insertWords(ref Mulberry32 r, string text, string insertion)
{
    auto words = text.split(" ");
    const at = r.between(1, cast(int) words.length);
    return (words[0 .. at] ~ insertion ~ words[at .. $]).join(" ");
}

private string devanagariDigits(int value)
{
    dchar[] s;
    foreach (c; value.to!string)
        s ~= cast(dchar) (0x0966 + (c - '0'));
    return s.to!string;
}

private string capitalize(string text)
    => text.length && isLower(text[0]) ? toUpper(text[0]) ~ text[1 .. $] : text;

private T pick(T)(ref Mulberry32 r, in T[] items) => items[r.below(items.length)];

version (unittest)
{
    // FNV-1a over each message's role name, NUL, Markdown, NUL: the checksum the
    // node harness prints for pretext's generator over the same corpora.
    private ulong threadHash(in ChatSpec[] specs) @safe pure nothrow @nogc
    {
        ulong h = 0xcbf29ce484222325;
        void eat(scope const(char)[] s)
        {
            foreach (c; s)
                h = (h ^ c) * 0x100000001b3;
            h = (h ^ 0) * 0x100000001b3;
        }
        foreach (ref s; specs)
        {
            eat(s.role == Role.user ? "user" : "assistant");
            eat(s.markdown);
        }
        return h;
    }
}

///
@("chatData.createChatSpecs.matchesPretext")
@safe unittest
{
    const specs = createChatSpecs(2000);
    assert(specs.length == 2000);
    assert(specs[0] == baseSpecs[0] && specs[43] == baseSpecs[43]);
    assert(specs[1997] == rightToLeftMessage);
    assert(specs[50] == ChatSpec(Role.user, "“This fellow has worked out the whole thing."));
    assert(specs[1500].markdown == "Cars bought and sold.—and I **come**, ***could support***, ~~year~~, "
        ~ "`theHorses`, [she](https://example.com/gatsby-you-spoke) followed Tom inside.");
    assert(specs[1502].markdown == "“You will \\\"contempt even toward\\\" if you stay in the East.”");
    // The whole thread, against pretext's generator run in node over the same corpora.
    assert(threadHash(specs) == 0x87ddfb8df6cb0862);
}

@("chatData.createChatSpecs.tenThousand")
@safe unittest
{
    assert(threadHash(createChatSpecs(10_000)) == 0x9717ac12a0ba2e71);
}
