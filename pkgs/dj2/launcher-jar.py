"""Turn Cleanroom's unix_args.txt into a jar that `java -jar` can start.

The Cleanroom installer launches the server with `java -cp <124 jars>`. ZenUtils
(friendlyhj/ZenUtils#153) then reads java.class.path as if it were the single
jar of `java -jar` and dies on the colon-separated list. This writes a jar with
nothing but a manifest: Main-Class is Cleanroom's entry point and Class-Path is
that same list, so `java -jar` sees the same classpath while java.class.path is
one file.

Usage: launcher-jar.py <unix_args.txt> <out.jar>

The shape of unix_args.txt is checked exactly. If a Cleanroom release changes
it (adds JVM options, another main class, other program arguments), this fails
instead of producing a launcher that silently drops them. It also fails when
a classpath entry is missing (relative paths are checked from the current
directory), so the caller can reinstall Cleanroom.
"""

import os
import sys
import zipfile

MAIN = "top.outlands.foundation.boot.Foundation"
PROGRAM_ARGS = ["--tweakClass", "net.minecraftforge.fml.common.launcher.FMLServerTweaker"]


def wrap(line: str) -> bytes:
    """Manifest lines are at most 72 bytes; continuations start with a space."""
    data = line.encode()
    out = [data[:72]]
    data = data[72:]
    while data:
        out.append(b" " + data[:71])
        data = data[71:]
    return b"\r\n".join(out) + b"\r\n"


def main() -> None:
    args_file, out = sys.argv[1], sys.argv[2]
    lines = [l.strip() for l in open(args_file) if l.strip()]
    expected = ["-cp", "<classpath>", MAIN, *PROGRAM_ARGS]
    if len(lines) != len(expected) or lines[0] != "-cp" or lines[2:] != expected[2:]:
        sys.exit(
            f"{args_file} no longer has the expected shape {expected}, got {lines[:1] + ['…'] + lines[2:]}. "
            "Update pkgs/dj2/launcher-jar.py and the EXTRA_ARGS in hosts/office/minecraft.nix."
        )
    classpath = lines[1].split(":")
    missing = [p for p in classpath if not os.path.exists(p)]
    if missing:
        sys.exit(f"{len(missing)} classpath entries missing, first: {missing[0]}")
    manifest = (
        wrap("Manifest-Version: 1.0")
        + wrap(f"Main-Class: {MAIN}")
        + wrap("Class-Path: " + " ".join(classpath))
        + b"\r\n"
    )
    with zipfile.ZipFile(out, "w") as z:
        z.writestr("META-INF/MANIFEST.MF", manifest)
    print(f"{out}: {len(classpath)} classpath entries")


if __name__ == "__main__":
    main()
