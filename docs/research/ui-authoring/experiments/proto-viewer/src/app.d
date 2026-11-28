/// The viewer's entry point; the command line is `viewer.ViewerCli`.
module app;

import viewer : ViewerCli;

int main(string[] args)
{
    import sparkles.base.driver_libc : reexecOntoDriverGlibc;
    import sparkles.core_cli.args : runCli;

    // Before anything opens a driver: run on the drivers' glibc when theirs
    // is newer than the one this program was built with (Linux only).
    reexecOntoDriverGlibc();
    return runCli!ViewerCli(args);
}
