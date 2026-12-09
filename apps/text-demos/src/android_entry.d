/**
The text demos' Android entry: the activity's `sparkles_wsi_onCreate`. Its own
module, not app.d's: dub leaves a library's `app.d` out as a program's main,
and on Android the demos are the shared library a NativeActivity loads.
*/
module android_entry;

version (Android):

import cli : run;
import sparkles.wsi.platform.android : AndroidWsiMain;

/*
The APK's fonts, extracted into the app's data directory on the first launch
(and again when they change), are the faces the demos draw with — the same
bundle as on the desktop, not whatever the phone ships.
*/
mixin AndroidWsiMain!androidMain;

void androidMain()
{
    import std.file : exists, readText, remove;
    import std.path : buildPath;
    import std.string : splitLines;
    import sparkles.android.activity : internalDataPath;
    import sparkles.android.assets : extractAssetBundle;
    import sparkles.wsi.platform.android : logFailure;

    const data = internalDataPath;
    if (!extractAssetBundle(data, ["fonts"], buildPath(data, "assets-ready")))
        logFailure("text-demos: the APK's fonts could not be extracted");
    const fonts = buildPath(data, "fonts");

    // App-private, one-shot arguments (`--page`, `--shot`, …) select a page or
    // capture a frame without rebuilding the APK; consumed before the launch,
    // so the next one is interactive again.
    const next = buildPath(data, "next-launch.args");
    string[] args;
    if (next.exists)
    {
        args = next.readText.splitLines;
        next.remove();
    }
    if (run(["text-demos", "--font-dir", fonts] ~ args) != 0)
        logFailure("text-demos: the demos exited with an error");
}
