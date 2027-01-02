/**
Store ST32: every directory the protocol uses, and every protocol file it
opens to lock or probe, lies in the one tree of the top directory: on its
device, and the root of no mount, as the kernel reports it of the open
handle. A platform that cannot tell fails the check.
*/
module sparkles.store.mounts;

import sparkles.base.vfs.types : StatMask;

/**
ST32: whether the open handle `h` is on device `device` and is no mount
root (a bind mount of the same file system included). False when the
backend cannot report either.
*/
bool inTheTree(H)(ref H h, ulong device)
{
    static if (__traits(hasMember, H, "fsInfo"))
    {
        auto info = h.fsInfo();
        if (info.hasError || !info.value.mountRootKnown || info.value.mountRoot)
            return false;
        auto st = h.stat(StatMask.basic);
        return !st.hasError && st.value.device == device;
    }
    else
        return false;
}

/// ditto, for the entry `name` beneath the directory `dir`, opened by
/// descriptor; false when it cannot be opened.
bool dirInTheTree(D)(ref D dir, scope const(char)[] name, ulong device)
{
    auto sub = dir.walk(name);
    return !sub.hasError && inTheTree(sub.value, device);
}

/// The device the top directory `top` is on; false when it cannot be read.
bool deviceOf(D)(ref D top, out ulong device)
{
    auto st = top.stat(StatMask.basic);
    if (st.hasError)
        return false;
    device = st.value.device;
    return true;
}

/**
ST32: whether the file system of the top directory `top`, as the kernel
reports it, is on the allowlist: `ext4`, `xfs`, `btrfs`, `zfs` (OpenZFS 2.2
or later, whose no-replace rename the writable opener's probe checks), a
`tmpfs` known to be mounted with `inode64`, and `apfs`. One list for every
platform: none reports another's types. False, with `why`, otherwise.
*/
bool onAllowlist(D)(ref D top, out string why)
{
    import sparkles.base.vfs.types : FsType;

    static if (__traits(hasMember, D, "fsInfo"))
    {
        auto info = top.fsInfo();
        if (info.hasError)
        {
            why = "its file system cannot be told";
            return false;
        }
        switch (info.value.type)
        {
            case FsType.ext4:
                // ext2 and ext3 share ext4's magic number: the mount's own
                // type must say `ext4` (codex review 20). The fake has no
                // mount table; it names `ext4` only when a test says so.
                if (info.value.mountTypeName == "ext4")
                    return true;
                why = info.value.mountTypeLength ? "its file system is " ~ info.value.mountTypeName.idup
                    ~ ", not ext4 (ST32)" : "its ext-family file system's version cannot be told";
                return false;
            case FsType.xfs, FsType.btrfs, FsType.zfs, FsType.apfs:
                return true;
            case FsType.tmpfs:
                if (info.value.inode64Known && info.value.inode64)
                    return true;
                why = "a tmpfs without 64-bit inodes, or not known to have them ("
                    ~ (info.value.inode64Basis.length ? info.value.inode64Basis : "its inode width cannot be told")
                    ~ "): its inode numbers can wrap into reuse (A5)";
                return false;
            default:
                why = "its file system is not one the store allows (ST32)";
                return false;
        }
    }
    else
    {
        why = "its file system cannot be told";
        return false;
    }
}
