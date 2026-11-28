# Flutter widget-rebuild probes

The headless widget tests behind every `probe (Flutter 3.47.4, …)` block in
[Flutter](../../flutter.md). `probe_ui/` is a `flutter create` app (Linux
platform only) whose `test/` holds the probes; `lib/eq_probe.dart` is the
`flutter analyze` case.

| test                     | the page's block                                                 |
| ------------------------ | ---------------------------------------------------------------- |
| `lib/eq_probe.dart`      | `flutter analyze`: `==` and `hashCode` overrides on a widget     |
| `test/eq_test.dart`      | the same override, honoured over four pumps                      |
| `test/rebuild_test.dart` | `const` and cached children skipped across `setState`            |
| `test/keys_test.dart`    | reorder without keys, with `ValueKey`, mixed; reparent by key    |
| `test/render_test.dart`  | layout and paint regions under `RepaintBoundary`                 |
| `test/syntax_test.dart`  | a primary constructor and dot shorthands on a widget (Dart 3.13) |

Kept: the sources, `pubspec.yaml` with its `pubspec.lock`, `.metadata` and
the analysis options. Not kept: `build/`, `.dart_tool/`, the IDE files, and the
generated `linux/` runner, which `flutter test` does not use (`flutter create
--platforms=linux .` regenerates it). The scratch directory also held
`my_app`, an unmodified `flutter create` template; it is not kept.

## Running

Flutter 3.47.4 is nixpkgs' `flutter`, carried by the opt-in `ui-research` dev
shell (not the default one). From the repository root:

```bash
nix develop .#ui-research -c bash -c \
    'cd docs/research/reactive-programming/experiments/flutter/probe_ui && flutter test'
nix develop .#ui-research -c bash -c \
    'cd docs/research/reactive-programming/experiments/flutter/probe_ui && flutter analyze'
```

`flutter test` first fetches the packages `pubspec.lock` pins from pub.dev.
Re-run on 2026-11-28: all six tests pass and print exactly the blocks the page
quotes; `flutter analyze` reports the page's two
`invalid_override_of_non_virtual_member` warnings among its ten issues (the
rest are `avoid_print` infos in the tests).
