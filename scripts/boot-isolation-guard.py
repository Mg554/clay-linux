#!/usr/bin/env python3
"""Fail-closed isolation guard for any boot test that touches a CLAY image.

Why this exists
---------------
Twice now a boot test has written to the release artifact, and twice the cause was the
same shape: the harness was *intended* to use a throwaway, and the intended path was
edited while the path QEMU actually used was hardcoded somewhere else.

    -drive "format=raw,file={ROOT}/clay.img,if=virtio"   <- what ran
    IMAGES = [ ...throwaway... ]                        <- what was edited

Both times the corruption was caught only by hashing the release image afterwards. That
check is kept, but it is a detector, not a guard: it reports damage after the fact.

So isolation is established here by reading **what is actually going to be executed**,
not by reading what was edited. The rule this module enforces:

    RELEASE_ARTIFACT != BOOT_TARGET

compared by realpath AND by (st_dev, st_ino), so a hardlink, a symlink, a bind mount or
a `..` path cannot slip past a filename comparison.

Three things a caller must do, and this module refuses to let it skip them:

1. Declare the release artifact.
2. Declare the boot target, then *prove* every image QEMU will open is not the artifact.
3. Hash the artifact before and after, and fail if it moved.

A guard that can be forgotten is not a guard, so `guard_boot()` is meant to be the only
supported way to launch a VM: it takes the finished argv, inspects it, and raises rather
than spawning.

Governed by docs/testing-principles.md. No rule there is restated or weakened here.
"""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
import sys


# -drive file=PATH, -hda PATH, -blockdev driver=file,filename=PATH, and the qcow2/raw
# spelling of the same thing. Anything that can name a host file QEMU will open.
_PATH_ARG = re.compile(
    r"(?:file|filename|file.filename|image_file)="
    r"|(?:^|-)hda"
)


class IsolationError(RuntimeError):
    """Raised when a boot would touch the release artifact, or after it did."""


def _resolve(path: str) -> tuple[str, int, int]:
    """Return (realpath, st_dev, st_ino).

    Identity is by inode, not by name. A hardlink to the artifact is a different name
    and the same file; only the inode tells the truth.
    """
    real = os.path.realpath(path)
    try:
        st = os.stat(real)
    except FileNotFoundError:
        return real, -1, -1
    return real, st.st_dev, st.st_ino


def sha256(path: str, chunk: int = 1 << 22) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def images_in_argv(argv: list[str]) -> list[str]:
    """Extract every host image path QEMU would open from a finished argv.

    Parsed from the argv that will actually be executed. This is the whole point: the
    caller cannot assert an intent here, because nothing here reads the caller's
    intentions -- only the command line.
    """
    found: list[str] = []
    skip_next = False
    for i, arg in enumerate(argv):
        if skip_next:
            skip_next = False
            continue
        if arg in ("-hda", "-hdb", "-hdc", "-hdd", "-cdrom", "-fda", "-fdb"):
            if i + 1 < len(argv):
                found.append(argv[i + 1])
            continue
        if arg.startswith("-drive") or "filename=" in arg or "file=" in arg:
            for part in arg.split(","):
                if part.startswith(("file=", "filename=", "file.filename=", "image_file=")):
                    found.append(part.split("=", 1)[1])
    return [f for f in found if f and f not in ("raw", "qcow2") and not f.startswith("if=")]


class BootGuard:
    """Declares the release artifact, then vouches for one boot.

    Written as a plain class rather than a @dataclass on purpose. @dataclass resolves its
    fields through sys.modules[cls.__module__], so loading this file with the
    spec_from_file_location pattern the harnesses use raises AttributeError at import time
    and the guard would never run -- which is the worst possible failure for a safety
    mechanism. This module must load under any import style.
    """

    def __init__(self, release_artifact: str, label: str = "boot test") -> None:
        self.release_artifact = release_artifact
        self.label = label
        if not os.path.exists(release_artifact):
            raise IsolationError(f"release artifact does not exist: {release_artifact}")
        self._real = _resolve(release_artifact)
        self._before = sha256(release_artifact)

    # -- the invariant ------------------------------------------------------------
    def check_argv(self, argv: list[str]) -> list[str]:
        """Verify no image in argv is the release artifact. Raises if one is.

        Returns the resolved boot targets for the record, so the log states what was
        booted rather than what was intended.
        """
        targets = images_in_argv(argv)
        if not targets:
            raise IsolationError(
                f"{self.label}: no bootable image found in argv; refusing to run. "
                "An empty target list must not be read as 'safe'."
            )
        real_r, dev_r, ino_r = self._real
        for t in targets:
            real_t, dev_t, ino_t = _resolve(t)
            same_inode = (ino_r != -1 and ino_t != -1 and dev_r == dev_t and ino_r == ino_t)
            same_path = os.path.normpath(real_t) == os.path.normpath(real_r)
            if same_inode or same_path:
                raise IsolationError(
                    f"{self.label}: REFUSING TO BOOT.\n"
                    f"  release artifact : {self.release_artifact}\n"
                    f"                     realpath {real_r} dev={dev_r} ino={ino_r}\n"
                    f"  boot target      : {t}\n"
                    f"                     realpath {real_t} dev={dev_t} ino={ino_t}\n"
                    f"  matched by       : {'inode identity' if same_inode else 'realpath'}\n"
                    "Copy the image to a scratch path and boot the copy. The release "
                    "artifact is not a test input."
                )
        return [(t, _resolve(t)[0]) for t in targets]

    # -- the detector ------------------------------------------------------------
    def verify_unchanged(self) -> None:
        """Hash again and fail if the artifact moved. Call after the VM exits."""
        after = sha256(self.release_artifact)
        if after != self._before:
            raise IsolationError(
                f"{self.label}: THE RELEASE ARTIFACT WAS MODIFIED.\n"
                f"  before {self._before}\n"
                f"  after  {after}\n"
                "This is the same defect the hash check has caught twice already. Treat "
                "the artifact as compromised: rebuild it, do not ship it."
            )

    def report(self) -> None:
        print(f"  release artifact : {self.release_artifact}")
        print(f"                     sha256 {self._before}")
        print(f"                     realpath {self._real[0]} ino={self._real[2]}")


def guard_boot(
    release_artifact: str,
    argv: list[str],
    label: str = "boot test",
    *,
    timeout: int | None = None,
) -> int:
    """The only supported way to launch a VM in this project.

    Proves isolation, runs, then re-proves the artifact is byte-identical. Returns the
    child's exit status; raises IsolationError if isolation was violated at any point.
    """
    g = BootGuard(release_artifact, label=label)
    targets = g.check_argv(argv)
    print(f"[guard] {label}")
    g.report()
    for t, real in targets:
        print(f"[guard]   boot target {t}")
        print(f"[guard]     -> {real}")
    print(f"[guard]   invariant RELEASE_ARTIFACT != BOOT_TARGET: holds")
    print(f"[guard] running: {' '.join(argv[:6])} ...")
    try:
        rc = subprocess.call(argv, timeout=timeout)
    finally:
        g.verify_unchanged()
        print(f"[guard] release artifact unchanged: {g._before}")
    return rc


if __name__ == "__main__":
    # Self-test: the guard must reject a self-referential boot and accept a copy.
    import tempfile

    with tempfile.TemporaryDirectory() as td:
        art = os.path.join(td, "clay.img")
        with open(art, "wb") as f:
            f.write(b"release-artifact-bytes" * 100)
        copy = os.path.join(td, "throwaway.img")
        with open(copy, "wb") as f:
            f.write(b"release-artifact-bytes" * 100)
        link = os.path.join(td, "hardlink.img")
        os.link(art, link)

        cases = [
            ("release artifact directly", art, False),
            ("symlink to the artifact", os.path.join(td, "..", os.path.basename(td), "clay.img"), False),
            ("hardlink to the artifact", link, False),
            ("distinct copy (same bytes)", copy, True),
            ("no image in argv at all", None, False),
        ]
        for name, target, should_pass in cases:
            argv = ["qemu-system-x86_64"]
            if target is not None:
                argv += ["-drive", f"format=raw,file={target},if=virtio"]
            g = BootGuard(art, label=name)
            try:
                g.check_argv(argv)
                ok = True
                why = ""
            except IsolationError as e:
                ok = False
                why = str(e).splitlines()[0]
            verdict = "OK  " if ok == should_pass else "BAD "
            print(f"{verdict}{name}: allowed={ok} expected={should_pass} {why}")
        print("self-test complete")