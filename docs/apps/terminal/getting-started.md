# Getting started

## Try it without cloning

Assuming you have [Nix installed](https://nixos.org/download/) with
[flakes enabled](https://nix.dev/concepts/flakes.html), you can run the terminal
directly from GitHub:

```bash
nix run github:PetarKirov/sparkles#terminal
```

or install it into your profile:

```bash
nix profile add github:PetarKirov/sparkles#terminal
terminal --font "Fira Code" --font-size 14
```

Both commands fetch a prebuilt binary from the
[sparkles Cachix cache](https://sparkles.cachix.org) when available, and fall
back to building from source otherwise (the flake's `nixConfig` advertises
the cache; Nix will ask once whether to trust it).

## Track a task

Press `Ctrl+Shift+Space`, then `i` for Activity (on Android use
`Ctrl+Alt+Space`, then `i`). Choose a row to focus its pane. Use the arrow
keys or `j` and `k` to select and Enter to open. Try these reports in a shell:

```sh
printf '\033]7501;state=working:app=demo:progress=45\007'
sleep 10
printf '\033]7501;state=done:app=demo:msg=UmVhZHk=\007'
```

`programStatus.enabled`, `showInTabs` and `showInPaneHeaders` default to
true. Set `programStatus.notify` to true for rate-limited alerts routed by
the notification settings. The Activity page shows the current state even
when the tab mark has been acknowledged.

## Offer to resume a program

Resume is off by default. To enable it, keep workspace restore enabled,
add this section to `config.json` and restart:

```json
{
  "programResume": { "mode": "ask" }
}
```

On Linux and Android, programs implementing OSC 7577 can now save a restart command. The command
may include secrets. At the next startup, check the directory and arguments
before choosing Resume or pressing `r`, then Enter. Back or Enter alone
discards the offer. Each offer is used once. Spaces within an argument
appear as `\x20`, and non-ASCII bytes appear as hex escapes.
Normal explicit commands still
come back at the exit prompt.

On Linux, programs launched under Bash return as foreground jobs after
the first prompt hooks run. An initial program or a program under another
shell starts directly. On Android the plain shell uses its own session
environment. A bootstrap session requires `programResume.guestLauncher`,
an absolute executable path to a trusted adapter that takes the guest
directory (empty for the guest default), then the complete argument vector.
It must enter the configured guest and refuse inaccessible directories.
Leave resume off if the adapter cannot provide those guarantees.

`trusted` mode permits unattended execution for an initial local process
only when `programResume.trustedArgv` matches the entire vector, including
an absolute executable, and `programResume.trustedCwd` matches the reported
absolute directory. Other commands still require review. Any local child
with the token can request a launch. Keep the token out of logs, remote
environments and restricted children.

## Prerequisites

sparkles:terminal runs on Linux. Building it needs the D toolchain, raylib,
libghostty-vt, fontconfig, FreeType, and HarfBuzz — all provided by the
repository's Nix dev shell:

```bash
nix develop   # or let direnv activate it
```

## Build and run

```bash
dub run :terminal
```

This opens a 100×30 window running your login shell (from `$SHELL`), with
`TERM` set to `xterm-256color`.

Arguments after the first `--` go to the terminal instead of dub:

```bash
dub run :terminal -- --font "JetBrainsMono Nerd Font" --font-size 14
dub run :terminal -- --window-width 120 --window-height 40
```

## Choosing a font

`--font` accepts either a file path or a fontconfig name:

```bash
dub run :terminal -- --font /path/to/font.ttf
dub run :terminal -- --font "Fira Code"
```

Names are resolved with `fc-match`. Bold and italic faces of the same family
are picked up automatically; if a face is missing, the style is approximated
(double-strike for bold, a slant offset for italic). Glyphs the chosen font
lacks fall back to a Nerd Font and a common monospace font, when installed.

Shaped clusters also search installed fonts, including color emoji fonts.
For a self-contained font set (including Noto script and emoji fallbacks),
build the bundle and select its directory:

```bash
nix build .#sparkles-fonts --out-link result-fonts
dub run :terminal -- --font DejaVuSansMono --font-dir ./result-fonts/fonts
```

With `--font-dir`, names resolve against files in that directory rather than
fontconfig aliases such as `monospace`. Cell graphics do not require fallback
fonts: blocks, braille, box drawing, and mosaics are drawn procedurally.

## Running a command instead of a shell

Everything after a second `--` is a command, run via your shell's `-c` (so
aliases, builtins, and pipes work). The terminal follows its
[exit behavior](./reference/cli.md#exit-behavior) when the command finishes:

```bash
dub run :terminal -- -- htop
dub run :terminal -- --exit-behavior hold -- ls --color -l
dub run :terminal -- -- 'git log --oneline | head -20'
```

By default (`hold-on-failure`) the window closes on a clean exit but stays
open showing the output — plus an exit-status banner — when the command
fails, so errors don't vanish with the window.

## Next steps

- Skim the [key and mouse bindings](./reference/bindings.md) — selection,
  clipboard, scrollback, font zoom, clickable links.
- See the [CLI reference](./reference/cli.md) for all options, including
  routing icon codepoints to a specific font with `--font-codepoint-map`.
