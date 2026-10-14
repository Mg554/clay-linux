#!/usr/bin/env python3
"""Fail-closed guard for CLAY scratch-build output paths.

Why this exists
---------------
F.20 established two facts that make "just bind it read-only" insufficient:

  1. bubblewrap does NOT reject duplicate bind destinations. Given
         --ro-bind PROTECTED /p --bind SCRATCH /p
     it mounts both, last one wins, and /p ends up READ-WRITE. F.20 observed
     this directly: the mount table showed the ro entry and then the rw entry,
     and a write through /p succeeded. bubblewrap raised nothing.

  2. A read-only bind protects exactly one pathname. F.20 bound the host root
     at /host in the same namespace and then wrote to the protected file
     through that alternate path, successfully, as uid 0. The ro bind was still
     in place the whole time and still enforced -- on /p. It simply was not the
     only way to reach the file.

So a scratch build cannot be made safe by adding one flag. It has to be safe as
a whole configuration, and the configuration has to be validated *before* any
workload starts. That is this file.

What it does
------------
    check    validate paths + bind specifications, then exit 0 or non-zero
    snapshot record a manifest of the protected tree (for after-the-fact diff)
    verify   compare a tree against a previously recorded manifest

What it does NOT do
-------------------
It does not observe runtime writes and it does not sandbox anything. See
build/scratch/phaseF21/THREAT-MODEL.md, which keeps the four claim categories
separate on purpose. A passing `check` means:

    "this configuration was understood, and contains no declared writable
     destination that overlaps or aliases the protected tree"

It does NOT mean the protected artifacts cannot be modified, and it must never
be reported as complete write confinement. That would require runtime write
observation (category C), which is not implemented.

Argument handling
-----------------
Bind specifications arrive as STRUCTURED TOKENS: a Python list passed to
main(), or a file with one argument per line. There is no shell parsing, no
`eval`, no `shlex` on untrusted text, and no unquoted expansion anywhere in this
file. The supported grammar is four forms and is documented in the threat model;
anything else is refused, because an unrecognised form is a form this guard has
no test for.

Governed by docs/testing-principles.md. No rule there is restated or weakened.
"""

from __future__ import annotations

import hashlib
import json
import os
import stat
import sys

VERSION = "1"

# The only bind forms this guard understands. Deliberately minimal: every other
# bubblewrap bind/overlay form can create a writable alias of protected data and
# has no test here, so it is refused rather than assumed harmless.
BIND_FORMS = {
    "--ro-bind": ("ro", False),
    "--bind": ("rw", False),
    "--ro-bind-try": ("ro", True),
    "--bind-try": ("rw", True),
}

EXIT_OK = 0
EXIT_REJECT = 2       # configuration is unsafe; do not start the workload
EXIT_USAGE = 3        # malformed invocation of the guard itself
EXIT_UNAVAILABLE = 4  # a required invariant could not be established


class Reject(Exception):
    """Configuration refused. Carries the exit code it should produce."""

    def __init__(self, msg, code=EXIT_REJECT):
        super().__init__(msg)
        self.code = code


def _say(msg):
    print("[build-output-guard] " + msg, file=sys.stderr)


# ---------------------------------------------------------------- path helpers

def canonical(path, what):
    """realpath + stat, failing closed if either is unavailable.

    realpath without stat is not enough: a path can resolve to a name whose
    target has been swapped between the check and the use. We take both and the
    caller may compare (st_dev, st_ino) ancestry as well.
    """
    if not path:
        raise Reject("%s: empty path" % what)
    real = os.path.realpath(path)
    try:
        st = os.stat(real)
    except OSError as e:
        # Distinguish "not there" from "not permitted" -- a caller (or a human
        # reading a log) needs to know which precondition failed.
        raise Reject("%s: cannot stat %s: %s" % (what, real, e.strerror))
    return real, st


def is_ancestor(anc, desc):
    """True if `anc` is a path-component ancestor of (or equal to) `desc`.

    Both must already be realpath'd. Uses component boundaries so that
    /a/bc is NOT treated as an ancestor of /a/bcd.
    """
    if anc == desc:
        return True
    if not anc.endswith("/"):
        anc += "/"
    return desc.startswith(anc)


def overlaps(a, b):
    return is_ancestor(a, b) or is_ancestor(b, a)


def has_dotdot(path):
    return any(part == ".." for part in path.split("/"))


# ---------------------------------------------------------------- bind parsing

def parse_binds(tokens):
    """Parse argv tokens into structured bind records.

    Returns a list of dicts: {opt, mode, allow_missing, src, dest, raw}.
    Raises Reject on anything outside the supported grammar.
    """
    out = []
    i = 0
    n = len(tokens)
    while i < n:
        opt = tokens[i]
        if opt in BIND_FORMS:
            if i + 2 >= n:
                raise Reject("malformed bind spec: %s requires SRC and DEST" % opt)
            mode, allow_missing = BIND_FORMS[opt]
            out.append({
                "opt": opt, "mode": mode, "allow_missing": allow_missing,
                "src": tokens[i + 1], "dest": tokens[i + 2],
                "raw": [opt, tokens[i + 1], tokens[i + 2]],
            })
            i += 3
            continue
        if opt.startswith("-"):
            raise Reject(
                "unsupported option %r: the guard supports only %s"
                % (opt, " ".join(sorted(BIND_FORMS))))
        raise Reject("unexpected non-option token %r in bind list" % opt)
    return out


# ------------------------------------------------------------------- category A

def check_paths(protected, output_root, scratch_root):
    """Validate the three declared roots. Returns resolved forms."""
    prot_real, prot_st = canonical(protected, "protected path")
    if not stat.S_ISDIR(prot_st.st_mode):
        raise Reject("protected path is not a directory: %s" % prot_real)
    if not os.access(prot_real, os.R_OK | os.X_OK):
        raise Reject("protected path is not readable: %s" % prot_real)

    out_real, out_st = canonical(output_root, "output root")
    if not stat.S_ISDIR(out_st.st_mode):
        raise Reject("output root is not a directory: %s" % out_real)
    if not os.access(out_real, os.W_OK | os.X_OK):
        raise Reject("output root is not writable: %s" % out_real)

    scr_real, scr_st = canonical(scratch_root, "scratch root")
    if not stat.S_ISDIR(scr_st.st_mode):
        raise Reject("scratch root is not a directory: %s" % scr_real)

    # The output root must live INSIDE the declared scratch area. Without this an
    # "output root" of / or of the project root would sail through every other
    # check while still being able to reach protected data.
    if not is_ancestor(scr_real, out_real):
        raise Reject("output root %s is outside the declared scratch root %s"
                     % (out_real, scr_real))

    if overlaps(out_real, prot_real):
        raise Reject(
            "output root and protected path overlap: %s vs %s "
            "(writing into the output root could modify protected data)"
            % (out_real, prot_real))

    return {
        "protected": prot_real, "protected_stat": prot_st,
        "output_root": out_real, "output_stat": out_st,
        "scratch_root": scr_real,
    }


# ------------------------------------------------------------------- category B

def check_binds(binds, protected_real):
    """Validate the bind specification against the protected path.

    Returns a description of the effective layout. Rejects:
      * missing sources (unless a -try form)
      * relative or '..' destinations
      * duplicate destinations (any order, any mix of ro/rw)
      * writable destinations overlapping read-only ones
      * writable destinations that canonicalize onto protected data
    """
    seen_dest = {}
    effective = []

    for b in binds:
        src, dest = b["src"], b["dest"]

        # --- destination shape -------------------------------------------
        if dest == "":
            raise Reject("bind %s: empty destination" % b["opt"])
        if not dest.startswith("/"):
            raise Reject("bind %s: destination must be absolute, got %r"
                         % (b["opt"], dest))
        if has_dotdot(dest):
            raise Reject("bind %s: destination contains '..': %r"
                         % (b["opt"], dest))

        # --- source existence --------------------------------------------
        if not b["allow_missing"]:
            if not os.path.exists(src):
                raise Reject("bind %s: source does not exist: %s" % (b["opt"], src))
        elif os.path.isdir(src) and not os.access(src, os.R_OK | os.X_OK):
            raise Reject("bind %s: source exists but is not readable: %s"
                         % (b["opt"], src))

        # --- duplicate destination ----------------------------------------
        # Rejected regardless of order. F.20 case A: ro first then rw leaves /p
        # writable. Case B: rw first then ro looks fine -- but it is the same
        # ambiguity, and a future reader cannot tell which was intended, so it
        # is refused too rather than reasoned about.
        if dest in seen_dest:
            prev = seen_dest[dest]
            raise Reject(
                "duplicate bind destination %s: %s and %s "
                "(the later bind silently wins; protection would be order-dependent)"
                % (dest, " ".join(prev["raw"]), " ".join(b["raw"])))
        seen_dest[dest] = b

        # --- source vs protected overlap ---------------------------------
        if os.path.exists(src):
            src_real, _ = canonical(src, "bind source %s" % src)
            if b["mode"] == "rw" and overlaps(src_real, protected_real):
                raise Reject(
                    "writable bind source overlaps the protected tree: %s -> %s"
                    % (src_real, protected_real))

        effective.append({
            "dest": dest, "mode": b["mode"], "src": src, "opt": b["opt"],
        })

    # --- cross-destination overlap ----------------------------------------
    # A writable destination that contains, or is contained by, a read-only one
    # changes what the read-only mount actually protects.
    for a in effective:
        for b in effective:
            if a is b:
                continue
            if not (is_ancestor(a["dest"], b["dest"]) or is_ancestor(b["dest"], a["dest"])):
                continue
            if a["dest"] == b["dest"]:
                continue  # already caught as duplicate
            if a["mode"] == "rw" and b["mode"] == "ro":
                raise Reject(
                    "writable destination %s (%s) contains read-only destination %s (%s): "
                    "the writable mount would shadow the read-only protection"
                    % (a["dest"], a["opt"], b["dest"], b["opt"]))
            if b["mode"] == "rw" and a["mode"] == "ro":
                raise Reject(
                    "writable destination %s (%s) is nested inside read-only destination "
                    "%s (%s): the nested mount is writable and would shadow it"
                    % (b["dest"], b["opt"], a["dest"], a["opt"]))

    # --- writable destination resolving onto protected data ---------------
    for e in effective:
        if e["mode"] != "rw":
            continue
        real = os.path.realpath(e["dest"])
        if overlaps(real, protected_real):
            raise Reject(
                "writable destination %s canonicalizes to %s which overlaps the "
                "protected tree %s" % (e["dest"], real, protected_real))

    return effective


def check_alternate_paths(paths, binds, effective):
    """Alternate-path rule.

    F.20 §5: binding the host root anywhere in the same namespace made the
    protected file writable through a pathname other than the ro-bound one,
    while the ro bind was still present and still enforcing.

    NOTE (F.21): this rule is enforced by the `rw source overlaps protected`
    check inside check_binds(), which is strictly broader -- it tests ancestry in
    both directions, whereas the narrower `is_ancestor(src, protected)` test that
    lived here was reachable only in cases check_binds had already rejected. This
    function is retained as an explicit statement of the rule and is called so the
    check is exercised rather than merely asserted; it is defence in depth, not a
    second independent barrier.
    """
    protected_real = paths["protected"]
    for e in effective:
        if e["mode"] != "rw":
            continue
        src_real = os.path.realpath(e["src"])
        if is_ancestor(src_real, protected_real) and src_real != protected_real:
            raise Reject(
                "alternate path to protected data: writable bind source %s "
                "is an ancestor of the protected tree %s"
                % (src_real, protected_real))


# ------------------------------------------------------- category D: integrity

def _hash_file(path, st, chunk=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def snapshot_tree(root):
    """Manifest of every entry under root: relpath, size, mtime_ns, sha256."""
    root_real = os.path.realpath(root)
    entries = {}
    for dirpath, dirnames, filenames in os.walk(root_real):
        dirnames.sort()
        for name in sorted(dirnames):
            p = os.path.join(dirpath, name)
            rel = os.path.relpath(p, root_real)
            try:
                st = os.lstat(p)
            except OSError as e:
                raise Reject("snapshot: cannot lstat %s: %s" % (p, e.strerror))
            entries[rel + "/"] = {
                "type": "dir", "size": st.st_size,
                "mtime_ns": st.st_mtime_ns, "mode": stat.S_IMODE(st.st_mode),
            }
        for name in sorted(filenames):
            p = os.path.join(dirpath, name)
            rel = os.path.relpath(p, root_real)
            try:
                st = os.lstat(p)
            except OSError as e:
                raise Reject("snapshot: cannot lstat %s: %s" % (p, e.strerror))
            rec = {
                "type": "link" if stat.S_ISLNK(st.st_mode) else "file",
                "size": st.st_size, "mtime_ns": st.st_mtime_ns,
                "mode": stat.S_IMODE(st.st_mode),
            }
            if rec["type"] == "file":
                # Hash through the real file, following a symlink, because the
                # question "did the protected content change" is about content.
                try:
                    rec["sha256"] = _hash_file(p, st)
                except OSError as e:
                    raise Reject("snapshot: cannot read %s: %s" % (p, e.strerror))
            else:
                rec["target"] = os.readlink(p)
            entries[rel] = rec
    return {"version": VERSION, "root": root_real, "entries": entries}


def compare_manifest(old, new):
    """Return (changed, missing, added). Empty change lists mean identical."""
    oe, ne = old.get("entries", {}), new.get("entries", {})
    changed, missing, added = [], [], []
    for k in sorted(set(oe) | set(ne)):
        if k in oe and k not in ne:
            missing.append(k)
        elif k in ne and k not in oe:
            added.append(k)
        else:
            a, b = oe[k], ne[k]
            if a.get("type") != b.get("type"):
                changed.append(k)
                continue
            if a.get("type") == "file":
                if a.get("sha256") != b.get("sha256") or a.get("size") != b.get("size"):
                    changed.append(k)
            else:
                if a.get("target") != b.get("target") or a.get("mode") != b.get("mode"):
                    changed.append(k)
    return changed, missing, added


# ------------------------------------------------------- category D: write targets

def _deepest_existing(path):
    """Walk up until something exists; return (realpath_of_existing_prefix, suffix).

    A proposed output usually does not exist yet. Its PARENT is what decides where
    the write lands, so the parent has to be resolved -- otherwise a nonexistent
    path whose parent is a symlink into protected data sails through every check.
    """
    suffix = []
    cur = path
    while True:
        real = os.path.realpath(cur)
        if os.path.exists(real):
            return real, suffix
        parent = os.path.dirname(cur.rstrip("/"))
        if not parent or parent == cur:
            return real, suffix
        suffix.append(os.path.basename(cur))
        cur = parent


def _protected_identity(protected_paths):
    """(dev, ino) of every protected entry, for identity-based matching.

    Path comparison alone is not enough: a bind mount, a hardlink, or a different
    path to the same inode is the same protected bytes under a different name.
    """
    ids = set()
    for p in protected_paths:
        try:
            st = os.stat(p)
        except OSError:
            continue
        ids.add((st.st_dev, st.st_ino))
    return ids


def check_target(target, protected_paths, prot_ids, scratch_real=None,
                 relative_base=None):
    """Decide whether ONE proposed write target is safe.

    Rejects, failing closed:
      * a path that resolves (directly, through '..', through a symlink, or
        through a parent alias) onto protected data
      * a path whose existing inode IS a protected inode under another name
      * a relative path with no declared base -- it cannot be resolved safely
      * anything that cannot be resolved or stat'ed
    Never opens the target for writing and never mutates it.
    """
    if not isinstance(target, str) or target == "":
        raise Reject("target: empty or malformed path", EXIT_USAGE)
    if "\x00" in target:
        raise Reject("target: embedded NUL byte", EXIT_USAGE)

    if not os.path.isabs(target):
        # Guessing the caller's working directory is exactly how a guard gets
        # bypassed. Without a declared base, fail closed rather than assume.
        if relative_base is None:
            raise Reject("target %r is relative and no --relative-base was given; "
                         "refusing to guess" % target, EXIT_USAGE)
        target = os.path.join(relative_base, target)

    # '..' is normalised by realpath rather than rejected textually, so a
    # legitimate /safe/../build/x still works while /safe/../protected does not.
    # Textual prefix comparison would miss the traversal entirely.
    real, suffix = _deepest_existing(target)
    resolved = os.path.normpath(os.path.join(real, *reversed(suffix))) if suffix else real

    for prot in protected_paths:
        if resolved == prot or is_ancestor(prot, resolved):
            raise Reject(
                "target %s resolves to protected data (%s)" % (resolved, prot))
        if is_ancestor(resolved, prot):
            raise Reject(
                "target %s contains protected data (%s); writing there can "
                "modify it" % (resolved, prot))

    if os.path.exists(resolved):
        try:
            st = os.stat(resolved)
        except OSError as e:
            # Cannot establish identity => cannot clear the target.
            raise Reject("target %s cannot be stat'ed: %s" % (resolved, e.strerror),
                         EXIT_UNAVAILABLE)
        if (st.st_dev, st.st_ino) in prot_ids:
            raise Reject("target %s IS protected data by inode identity "
                         "(dev=%d ino=%d)" % (resolved, st.st_dev, st.st_ino))

    if scratch_real is not None and not is_ancestor(scratch_real, resolved):
        raise Reject("target %s is outside the declared scratch root %s"
                     % (resolved, scratch_real))
    return resolved


def cmd_check_target(opts, targets):
    if not opts["protected"]:
        _say("check-target requires --protected\n%s" % USAGE)
        return EXIT_USAGE
    if not targets:
        _say("check-target requires at least one target path\n%s" % USAGE)
        return EXIT_USAGE

    prot = []
    # Use every --protected given: a repeated flag must not silently drop the
    # earlier ones. os.pathsep is also accepted so one flag can carry a list.
    for p in (opts["protected_all"] or ([opts["protected"]] if opts["protected"] else [])):
        for part in p.split(os.pathsep):
            if part:
                real, _ = canonical(part, "protected path")
                if real not in prot:
                    prot.append(real)
    if not prot:
        _say("check-target requires at least one usable --protected path\n%s" % USAGE)
        return EXIT_USAGE
    prot_ids = _protected_identity(prot)
    scratch_real = None
    if opts["scratch_root"]:
        scratch_real, _ = canonical(opts["scratch_root"], "scratch root")

    _say("protected : %s" % ", ".join(prot))
    for t in targets:
        r = check_target(t, prot, prot_ids, scratch_real, opts["relative_base"])
        _say("accepted  : %s -> %s" % (t, r))
    _say("RESULT: all %d target(s) accepted" % len(targets))
    return EXIT_OK


# ------------------------------------------------------------------------ CLI

def cmd_check(opts, binds_tokens):
    paths = check_paths(opts["protected"], opts["output_root"], opts["scratch_root"])
    binds = parse_binds(binds_tokens)
    effective = check_binds(binds, paths["protected"])
    check_alternate_paths(paths, binds, effective)

    _say("protected : %s" % paths["protected"])
    _say("output    : %s (inside %s)" % (paths["output_root"], paths["scratch_root"]))
    _say("binds     : %d accepted" % len(effective))
    for e in effective:
        _say("            %-14s %s -> %s" % (e["opt"], e["src"], e["dest"]))
    if opts["snapshot"]:
        m = snapshot_tree(paths["protected"])
        with open(opts["snapshot"], "w") as f:
            json.dump(m, f, indent=1, sort_keys=True)
        _say("snapshot  : %d entries -> %s" % (len(m["entries"]), opts["snapshot"]))
    _say("RESULT: configuration accepted (category A/B preflight only)")
    return EXIT_OK


def cmd_verify(opts, manifest_path, snapshot_path):
    if not os.path.exists(manifest_path):
        raise Reject("manifest does not exist: %s" % manifest_path, EXIT_UNAVAILABLE)
    try:
        with open(manifest_path) as f:
            old = json.load(f)
    except (OSError, ValueError) as e:
        raise Reject("cannot read manifest %s: %s" % (manifest_path, e), EXIT_UNAVAILABLE)
    m = snapshot_tree(opts["protected"])
    if snapshot_path:
        with open(snapshot_path, "w") as f:
            json.dump(m, f, indent=1, sort_keys=True)
    changed, missing, added = compare_manifest(old, m)
    if changed or missing or added:
        _say("RESULT: PROTECTED TREE CHANGED")
        for k in changed[:20]:
            _say("  changed: %s" % k)
        for k in missing[:20]:
            _say("  missing: %s" % k)
        for k in added[:20]:
            _say("  added  : %s" % k)
        return EXIT_REJECT
    _say("RESULT: protected tree unchanged (%d entries compared)"
         % len(m["entries"]))
    return EXIT_OK


def _load_bind_file(path):
    """One argument per line. No shell parsing whatsoever."""
    try:
        with open(path) as f:
            lines = f.read().splitlines()
    except OSError as e:
        raise Reject("cannot read bind file %s: %s" % (path, e.strerror))
    return [l for l in lines if l.strip() and not l.lstrip().startswith("#")]


USAGE = """build-output-guard.py check   --protected DIR --output-root DIR \\
                                 --scratch-root DIR --binds-file F  \\
                                 [--snapshot OUT]
build-output-guard.py verify  --protected DIR --manifest M [--snapshot OUT]
build-output-guard.py parse   --binds-file F
build-output-guard.py check-target --protected DIR[:DIR...] TARGET [TARGET...]
                                 [--scratch-root DIR] [--relative-base DIR]
"""


def main(argv):
    if not argv:
        _say(USAGE)
        return EXIT_USAGE
    cmd = argv[0]
    rest = argv[1:]

    opts = {"protected": None, "output_root": None, "scratch_root": None,
            "snapshot": None, "binds_file": None, "manifest": None,
            "relative_base": None, "protected_all": []}
    targets = []

    i = 0
    while i < len(rest):
        a = rest[i]
        if a == "--relative-base":
            if i + 1 >= len(rest):
                _say("%s requires a value" % a)
                return EXIT_USAGE
            opts["relative_base"] = rest[i + 1]
            i += 2
            continue
        if a in ("--protected", "--output-root", "--scratch-root", "--snapshot",
                 "--binds-file", "--manifest"):
            if i + 1 >= len(rest):
                _say("%s requires a value" % a)
                return EXIT_USAGE
            key = a[2:].replace("-", "_")
            if key == "snapshot":
                opts["snapshot"] = rest[i + 1]
            else:
                # --protected may legitimately be repeated: the USAGE documents
                # several protected paths, and last-wins would silently drop all
                # but the final one -- which would make a protected artifact look
                # acceptable. Only check-target consumes the accumulated list;
                # the existing subcommands keep their original single-value
                # behaviour so nothing that worked before changes.
                if key == "protected":
                    opts["protected_all"].append(rest[i + 1])
                opts[key] = rest[i + 1]
            i += 2
            continue
        if a == "--relative-base":
            if i + 1 >= len(rest):
                _say("%s requires a value" % a)
                return EXIT_USAGE
            opts["relative_base"] = rest[i + 1]
            i += 2
            continue
        if a.startswith("--"):
            _say("unknown argument %r\n%s" % (a, USAGE))
            return EXIT_USAGE
        # Bare arguments are targets, and are only meaningful for check-target.
        if cmd == "check-target":
            targets.append(a)
            i += 1
            continue
        _say("unknown argument %r\n%s" % (a, USAGE))
        return EXIT_USAGE

    try:
        if cmd == "parse":
            toks = _load_bind_file(opts["binds_file"]) if opts["binds_file"] else []
            for b in parse_binds(toks):
                print("%s\t%s\t%s\t%s" % (b["opt"], b["mode"], b["src"], b["dest"]))
            return EXIT_OK

        if cmd == "check":
            for k in ("protected", "output_root", "scratch_root"):
                if not opts[k]:
                    _say("check requires --%s\n%s" % (k.replace("_", "-"), USAGE))
                    return EXIT_USAGE
            if opts["binds_file"]:
                toks = _load_bind_file(opts["binds_file"])
            else:
                # There is deliberately no --binds "<string>" form. A shell-style
                # string cannot be split into argv tokens without re-introducing the
                # quoting ambiguity this guard exists to remove, and splitting it
                # with shlex would be exactly the "shell-expanded string" input the
                # design forbids. Callers pass tokens (Python list) or a
                # one-argument-per-line file.
                toks = []
            return cmd_check(opts, toks)

        if cmd == "verify":
            if not opts["protected"] or not opts["manifest"]:
                _say("verify requires --protected and --manifest\n%s" % USAGE)
                return EXIT_USAGE
            return cmd_verify(opts, opts["manifest"], opts["snapshot"])

        if cmd == "check-target":
            return cmd_check_target(opts, targets)

        _say("unknown subcommand %r\n%s" % (cmd, USAGE))
        return EXIT_USAGE
    except Reject as e:
        _say("REJECTED: %s" % e)
        return e.code
    except OSError as e:
        # An unexpected I/O failure is UNKNOWN, and UNKNOWN is a failure.
        _say("UNAVAILABLE: %s" % e)
        return EXIT_UNAVAILABLE


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
