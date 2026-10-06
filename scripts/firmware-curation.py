#!/usr/bin/env python3
"""CLAY firmware curation and kernel/firmware compatibility gate.

This exists because the previous curation rule silently discarded 173 of the 199
upstream Intel blobs. The rule matched

    iwlwifi-(\\d+)-(\\d+)\\.ucode

whose family component is digits-only, and every modern Intel firmware family is
named descriptively (`6000g2b`, `7265D`, `8000C`, `9000-pu-b0-jf-b0`, `so-a0-jf-b0`,
`Qu-b0-hr-b0`, ...). A name the regex cannot match was a name nobody was told about:
the script printed `199 upstream files -> 26 kept` and exited 0. That is
docs/testing-principles.md 4.1 in a build script - absence of evidence reported as
success - and it hid four device families the driver needs, including the one in
the project's own hardware lab.

Three subcommands:

  required  --kernel-src DIR
      Families the kernel can request, derived from cfg/*.c MODULE_FIRMWARE()
      declarations. This is the driver's own statement of what it asks for.

  select    --upstream DIR
      Apply the curation policy and print one CLASS<TAB>NAME line per upstream file:
      KEEP, SUPERSEDED or PNVM. A file that cannot be classified is an error, so an
      unrecognised filename can never be dropped without saying so.

  inventory --kernel-src DIR --upstream DIR [--out FILE]
      Emit the reviewed expected-inventory file: one row per kernel-required family
      with the blob that must be shipped and why. Diff it against what the pins
      actually produce and any drift stops the build.

The policy is deliberately narrow:

  * one blob per family - the newest revision upstream carries. Intel ships exactly
    one revision per family anyway; the rest are historical and the driver loads the
    highest API revision it supports.
  * every .pnvm file. Those are per-module data, not revisions of each other. An
    earlier version of this script folded them into the same "newest" bucket and
    silently kept one of nine.
  * nothing else, and nothing silently.

The kernel/firmware relationship is not guessed. For each family the driver declares
a maximum API revision (`ucode_api_max`) and a minimum (`ucode_api_min`), and
iwl_request_firmware() walks down from the maximum to the minimum until a blob loads
(drivers/net/wireless/intel/iwlwifi/iwl-drv.c:225). So a family is satisfied when the
payload contains a revision in [min, max], and the inventory records which of the
three outcomes applies: EXACT (the declared maximum), FALLBACK (a lower revision the
driver's own fallback path accepts), or DIVERGENT (no blob exists upstream under the
name this kernel asks for).
"""

import argparse
import os
import re
import sys

# The family is everything up to the last -<digits>, and the greedy `.+` is doing real
# work: `iwlwifi-9000-pu-b0-jf-b0-46.ucode` must yield the family `iwlwifi-9000-pu-b0-jf-b0`
# and not stop at `jf-b0`.
#
# This also resolves a name that looks like a trap. `iwlwifi-gl-c0-fm-c0-c107.ucode`
# yields the family `iwlwifi-gl-c0-fm-c0-c` at revision 107 -- which is CORRECT, and the
# first version of this file got it wrong by treating `c107` as `c` + `107` and folding
# it into `iwlwifi-gl-c0-fm-c0`. That produced two false results at once: it made the
# c-series compete with the numeric series for "newest", so the numeric pick became
# `-c107`, a name the 6.12 driver never requests -- it builds the request with
# snprintf("%s-%d.ucode", pre, api) at iwl-drv.c:265, so only pure-numeric revisions
# are ever asked for. The c-series belongs to a later kernel that renamed those devices.
FAM_RE = re.compile(r"^(?P<family>iwlwifi-.+)-(?P<rev>\d+)\.ucode$")
C_REV_RE = re.compile(r"^iwlwifi-.+-c\d+\.ucode$")


# --------------------------------------------------------------------------------------
# what the kernel asks for
# --------------------------------------------------------------------------------------
def logical_lines(raw):
    """Yield (text, is_final_line_of_the_logical_line).

    C preprocessor macros here span lines with a trailing backslash, and kernel sources
    align them with tabs and trailing padding. Joining continuations with a plain regex
    substitution loses which line ENDED each macro, and a macro-block scanner that needs
    that boundary silently under-matches: `#define IWL_DEVICE_8000` was found and
    `#define IWL_DEVICE_8260`/`_8265` were not, which cost the `iwlwifi-8265` family its
    api_min and reported it FALLBACK-UNPROVEN. A parser defect that shows up as a
    firmware finding is the worst kind, so the boundary is carried explicitly.
    """
    buf = ""
    for line in raw.splitlines():
        if line.endswith("\\"):
            buf += line[:-1]
            continue
        yield (buf + line, True)
        buf = ""
    if buf:
        yield (buf, True)


def cfg_bodies(lines):
    """-> [(cfg_name, initialiser_body)] for every `struct iwl_cfg` in the file.

    Brace-matched rather than regexed. `struct iwl_cfg_trans_params` also appears in the
    same files and has the same prefix, and a non-greedy `.*?\\n\\};` happily matches
    across the difference; the check on the declared type is what keeps the two apart.
    """
    out = []
    i = 0
    while i < len(lines):
        m = re.match(r"(?:static\s+)?const struct iwl_cfg\s+(\w+)\s*=\s*\{", lines[i])
        if not m:
            i += 1
            continue
        body, depth, i = "", 1, i + 1
        while i < len(lines) and depth:
            body += lines[i] + "\n"
            depth += lines[i].count("{") - lines[i].count("}")
            i += 1
        out.append((m.group(1), body))
    return out


def kernel_required(kernel_src):
    """-> {family_prefix: (api_max, api_min_or_None)} from cfg/*.c.

    Two independent reads, because they answer different questions.

    The MAXIMUM comes from MODULE_FIRMWARE() declarations. That list is what modpost
    copies into the compiled module's .modinfo, so it is literally what
    `modinfo -F firmware iwlwifi.ko` prints -- the set of blobs the driver says it needs.

    The MINIMUM comes from the `struct iwl_cfg` initialisers, and it is only ever used to
    decide whether shipping a revision below the declared maximum is a legal fallback.
    iwl_request_firmware() (iwl-drv.c:225) walks `fw_index` down from ucode_api_max to
    ucode_api_min and retries, so any revision in [min, max] is accepted.

    Reading the minimum needs the macro layering, and that is the whole difficulty. From
    7000.c, in 6.12:

        #define IWL_DEVICE_7000_COMMON  .trans.device_family = ...
        #define IWL_DEVICE_7000          IWL_DEVICE_7000_COMMON,        \\
                                         .ucode_api_max = IWL7260_UCODE_API_MAX, \\
                                         .ucode_api_min = IWL7260_UCODE_API_MIN

    and then

        const struct iwl_cfg iwl7260_2ac_cfg = { .name = ..., IWL_DEVICE_7000, ... };

    So `.fw_name_pre` and `.ucode_api_min` are not adjacent, not in the same statement,
    and not even in the same construct: one is on the cfg initialiser, the other comes
    from a macro the cfg initialiser names. A regex that expects the three fields next to
    each other finds 4 of 61 families and reports the other 57 as "minimum unknown" --
    which looks like a firmware finding and is really a parser bug. This walks the actual
    layering instead.
    """
    cfg_dir = os.path.join(kernel_src, "cfg")
    if not os.path.isdir(cfg_dir):
        die("no cfg/ under %s -- is this a linux source tree?" % kernel_src)
    out = {}
    for fn in sorted(os.listdir(cfg_dir)):
        if not fn.endswith(".c"):
            continue
        raw = open(os.path.join(cfg_dir, fn), encoding="utf-8", errors="replace").read()
        lines = [t for t, _ in logical_lines(raw)]
        src = "\n".join(lines)
        nums = {m.group(1): int(m.group(2))
                for m in re.finditer(r"^#define\s+(\w+)\s+(\d+)\s*$", src, re.M)}
        pres = {m.group(1).removesuffix("_FW_PRE"): m.group(2)
                for m in re.finditer(r'^#define\s+(\w+)_FW_PRE\s+"([^"]+)"', src, re.M)}

        def resolve(tok):
            """A macro name or a bare integer, followed through nums[]."""
            if tok is None:
                return None
            return nums.get(tok, int(tok) if tok.isdigit() else None)

        # <FAM>_MODULE_FIRMWARE(api) -> <FAM>_FW_PRE "-" __stringify(api) ".ucode"
        modfam = {}
        for m in re.finditer(
                r'^#define\s+(\w+)_MODULE_FIRMWARE\(api\)\s+(\w+)_FW_PRE\s+"-"', src, re.M):
            modfam[m.group(1) + "_MODULE_FIRMWARE"] = pres.get(
                m.group(2).removesuffix("_FW_PRE"))
        declared = {}
        for m in re.finditer(r"^MODULE_FIRMWARE\((\w+)\((\w+)\)\);", src, re.M):
            pre, api = modfam.get(m.group(1)), resolve(m.group(2))
            if pre and isinstance(api, int):
                declared[pre] = max(declared.get(pre, 0), api)

        # IWL_DEVICE_* macros -> (fw_name_pre, api_max, api_min), following one level of
        # nesting (IWL_DEVICE_7000 -> IWL_DEVICE_7000_COMMON). The prefix belongs here as
        # well as on the cfg: IWL_DEVICE_6035 carries `.fw_name_pre = IWL6030_FW_PRE`, so
        # a cfg that only names the macro (iwl6035_2agn_cfg) still resolves its family.
        #
        # Scanned line by line over LOGICAL lines, accumulating while the line ends with a
        # continuation. A whole-file regex over joined text cannot tell where one #define
        # ends and the next begins once the tabs and trailing padding are collapsed, and
        # under-matching here is silent: `_8260` and `_8265` were skipped, so the
        # iwlwifi-8265 family lost its api_min and reported FALLBACK-UNPROVEN.
        devbounds = {}
        for text in lines:
            if not text.startswith("#define IWL_DEVICE_"):
                continue
            mm = re.match(r"#define\s+(IWL_DEVICE_[A-Z0-9_]+)\b(.*)$", text)
            if not mm:
                continue
            body = mm.group(2)
            pre = hi = lo = None
            for f in re.finditer(r"\.fw_name_pre\s*=\s*(\w+)", body):
                pre = pres.get(f.group(1).removesuffix("_FW_PRE"))
            for f in re.finditer(r"\.ucode_api_max\s*=\s*(\w+)", body):
                hi = resolve(f.group(1))
            for f in re.finditer(r"\.ucode_api_min\s*=\s*(\w+)", body):
                lo = resolve(f.group(1))
            if pre is None or hi is None or lo is None:
                for inner in re.findall(r"\b(IWL_DEVICE_[A-Z0-9_]+)\b", body):
                    b = devbounds.get(inner)
                    if b:
                        pre = pre or b[0]
                        hi = b[1] if hi is None else hi
                        lo = b[2] if lo is None else lo
            devbounds[mm.group(1)] = (pre, hi, lo)

        # Every family the file declares enters the matrix even if no cfg initialiser
        # resolves it. A family can be declared by MODULE_FIRMWARE and reachable only
        # through a macro this parser does not follow; dropping it from the matrix would
        # hide exactly the case the gate exists to catch.
        for pre, hi in declared.items():
            out.setdefault(pre, (hi, None))

        # Two shapes of `struct iwl_cfg`, and the second one is why a static
        # prefix-based parse is not enough on its own.
        #
        #   FIXED PREFIX: cfg/6000.c's iwl6000_3agn_cfg sets `.fw_name_pre = IWL6000_FW_PRE`,
        #   so one cfg maps to exactly one family.
        #
        #   MAC-GENERATED PREFIX: cfg/bz.c's iwl_cfg_bz sets only `.fw_name_mac = "bz"`, and
        #   the driver composes the real name at runtime in iwl_drv_get_fwname_pre()
        #   (iwl-drv.c:170) as
        #       "iwlwifi-%s-%c0-%s%s-%c0"   with mac_step, rf type, cdb and rf_step
        #   i.e. `iwlwifi-bz-a0-fm-c0`, `iwlwifi-bz-b0-gf4-a0`, ... -- a set the driver
        #   enumerates as MODULE_FIRMWARE() declarations at the top of the same file.
        #
        # So for the mac-generated shape the cfg's api bounds apply to EVERY declared
        # family whose stem is `iwlwifi-<fw_name_mac>-`. Attaching them to a single
        # prefix leaves 30 of 61 families with an unknown minimum, which then report
        # FALLBACK-UNPROVEN and read as a firmware defect rather than a parser gap.
        for name, body in cfg_bodies(lines):
            macros = re.findall(r"\b(IWL_DEVICE_[A-Z0-9_]+)\b", body)
            targets = []
            for f in re.finditer(r"\.fw_name_pre\s*=\s*(\w+)", body):
                pre = pres.get(f.group(1).removesuffix("_FW_PRE"))
                if pre and pre not in targets:
                    targets.append(pre)
            for nm in macros:
                b = devbounds.get(nm)
                if b and b[0] and b[0] not in targets:
                    targets.append(b[0])
            for f in re.finditer(r'\.fw_name_mac\s*=\s*"([^"]+)"', body):
                stem = "iwlwifi-%s-" % f.group(1)
                targets += [p for p in sorted(declared)
                            if p.startswith(stem) and p not in targets]

            hi, lo = None, None
            for nm in macros:
                b = devbounds.get(nm)
                if b:
                    if b[1] is not None:
                        hi = b[1] if hi is None else max(hi, b[1])
                    if b[2] is not None:
                        lo = b[2] if lo is None else min(lo, b[2])
            for f in re.finditer(r"\.ucode_api_min\s*=\s*(\w+)", body):
                v = resolve(f.group(1))
                if v is not None:
                    lo = v if lo is None else min(lo, v)

            for pre in targets:
                if pre not in declared:
                    continue
                dh = declared[pre]
                prev = out.get(pre)
                newhi = dh if hi is None else max(dh, hi)
                if prev is None:
                    out[pre] = (newhi, lo)
                else:
                    newlo = prev[1]
                    if lo is not None:
                        newlo = lo if newlo is None else min(newlo, lo)
                    out[pre] = (max(prev[0], newhi), newlo)
    return out


# --------------------------------------------------------------------------------------
# what the curation policy selects
# --------------------------------------------------------------------------------------
def select(upstream_dir):
    """-> (selection dict name->class, unclassified list)."""
    names = sorted(os.listdir(upstream_dir))
    newest = {}
    for n in names:
        m = FAM_RE.match(n)
        if m:
            f, rev = m.group("family"), int(m.group("rev"))
            if f not in newest or rev > newest[f]:
                newest[f] = rev
    sel, unclassified = {}, []
    for n in names:
        m = FAM_RE.match(n)
        if m and int(m.group("rev")) == newest[m.group("family")]:
            sel[n] = "KEEP"
        elif m:
            sel[n] = "SUPERSEDED"
        elif n.endswith(".pnvm"):
            sel[n] = "PNVM"
        elif C_REV_RE.match(n):
            # The c-series: iwlwifi-gl-c0-fm-c0-c107.ucode. A deliberate, named exclusion
            # rather than an accident, and it is a *grammar* exclusion, not a judgement
            # about which hardware to support.
            #
            # The pinned kernel builds every firmware request with
            #     snprintf(drv->firmware_name, ..., "%s-%d.ucode", fw_name_pre, api)
            # at iwl-drv.c:265, where `api` is an integer walked down from
            # ucode_api_max to ucode_api_min. So the ONLY names a 6.12.110 iwlwifi can
            # ever request are `<FW_PRE>-<integer>.ucode`. A `-c<integer>` name cannot be
            # constructed by that snprintf, and no cfg/*.c declares one, so these blobs
            # are unreachable from this kernel no matter what the payload contains.
            #
            # They are kept out of the payload for that reason and no other. Classifying
            # them UNCLASSIFIED would be wrong: the pipeline is not confused about them,
            # it has established they cannot be used. Failing the build on them would also
            # be wrong -- upstream gains names faster than any kernel can be pinned to,
            # so a hard failure here means CLAY can never build firmware again.
            sel[n] = "NOT-REQUESTED"
        else:
            sel[n] = "UNCLASSIFIED"
            unclassified.append(n)
    return sel, unclassified


# --------------------------------------------------------------------------------------
def die(msg, code=1):
    sys.stderr.write("FAIL firmware-curation: %s\n" % msg)
    sys.exit(code)


def cmd_required(a):
    req = kernel_required(a.kernel_src)
    for pre in sorted(req):
        mx, mn = req[pre]
        print("%s\t%d\t%s" % (pre, mx, mn if mn is not None else "UNKNOWN"))
    return 0


def cmd_select(a):
    sel, bad = select(a.upstream)
    tally = {}
    for n in sorted(sel):
        tally[sel[n]] = tally.get(sel[n], 0) + 1
        print("%s\t%s" % (sel[n], n))
    print("# %s" % ", ".join("%s=%d" % kv for kv in sorted(tally.items())), file=sys.stderr)
    if bad:
        die("%d upstream file(s) matched no curation rule: %s\n"
            "     An unrecognised name must be classified deliberately; dropping it silently\n"
            "     is the defect this tool was written to make impossible."
            % (len(bad), ", ".join(bad)))
    return 0


def build_rows(kernel_src, upstream_dir):
    req = kernel_required(kernel_src)
    sel, bad = select(upstream_dir)
    if bad:
        die("%d upstream file(s) matched no curation rule: %s" % (len(bad), ", ".join(bad)))
    shipped = {}
    for n, c in sel.items():
        m = FAM_RE.match(n)
        if c == "KEEP" and m:
            shipped[m.group("family")] = (int(m.group("rev")), n)
    rows = []
    for pre in sorted(req):
        mx, mn = req[pre]
        if pre in shipped:
            rev, name = shipped[pre]
            if rev == mx:
                status = "EXACT"
            elif mn is None:
                status = "FALLBACK-UNPROVEN"
            elif rev >= mn:
                status = "FALLBACK"
            else:
                status = "TOO-OLD"
            revs = ",".join(sorted(
                {FAM_RE.match(n).group("rev") for n, c in sel.items()
                 if c in ("KEEP", "SUPERSEDED") and FAM_RE.match(n)
                 and FAM_RE.match(n).group("family") == pre},
                key=int))
            rows.append((pre, mx, revs or "-", name, status))
        else:
            rows.append((pre, mx, "-", "-", "DIVERGENT"))
    return rows


def cmd_inventory(a):
    rows = build_rows(a.kernel_src, a.upstream)
    lines = [
        "# CLAY firmware inventory -- the reviewed contract between the pinned kernel and",
        "# the pinned linux-firmware revision. Regenerate with `firmware-curation.py",
        "# inventory`, read the diff, and commit it. A change to either pin changes this",
        "# file, and fetch-firmware.sh refuses to build when it does not match.",
        "#",
        "# family\tkernel_api_max\tupstream_revisions\tshipped_blob\tstatus",
        "#",
        "# An empty field is written as `-`, never left blank. Tab is IFS whitespace, so a"
        "# run of two tabs collapses in `read -r a b c d e` and a row with two empty fields"
        "# silently shifts every field after them -- a DIVERGENT row then reads as"
        "# status='' and a consumer switching on the status sees an unknown state."
        "# Observed here: 24 DIVERGENT rows reported as 'no blob, no status'.",
        "#",
        "# EXACT              the shipped blob is the API revision the kernel asks for first",
        "# FALLBACK           shipped revision is below api_max but >= api_min, so the",
        "#                    driver's own iwl_request_firmware() retry path accepts it",
        "# DIVERGENT          no blob exists upstream under the family name this kernel",
        "#                    requests; these devices are not supported by this pin pair",
        "# TOO-OLD            shipped revision is below api_min: a real defect, FAIL",
        "# FALLBACK-UNPROVEN  api_min could not be read from the driver source: FAIL",
        "",
    ]
    for r in rows:
        lines.append("%s\t%d\t%s\t%s\t%s" % r)
    text = "\n".join(lines) + "\n"
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            f.write(text)
        sys.stderr.write("wrote %s (%d families)\n" % (a.out, len(rows)))
    else:
        sys.stdout.write(text)
    return 0


def cmd_verify(a):
    """Re-derive and compare. Exit 0 only if the pins produce exactly this inventory."""
    rows = build_rows(a.kernel_src, a.upstream)
    derived = ["%s\t%d\t%s\t%s\t%s" % r for r in rows]
    committed = []
    for line in open(a.inventory, encoding="utf-8"):
        if line.startswith("#") or not line.strip():
            continue
        committed.append(line.rstrip("\n"))
    if derived == committed:
        print("firmware inventory: OK (%d kernel-required families)" % len(derived))
        bad = [r for r in rows if r[4] in ("TOO-OLD", "FALLBACK-UNPROVEN")]
        for r in bad:
            print("  %-28s %s" % (r[0], r[4]))
        if bad:
            die("%d family/families cannot be proven usable -- see above" % len(bad))
        # DIVERGENT is reported, not failed. It is a measured, bounded limitation of the
        # pin pair -- these families have no blob upstream under the name this kernel
        # requests -- and it is in the committed inventory for exactly that reason: the
        # count changing is a change someone has to look at, and every name is visible.
        ndiv = sum(1 for r in rows if r[4] == "DIVERGENT")
        if ndiv:
            print("  %d famil(y/ies) DIVERGENT: no upstream blob under the name this kernel"
                  " requests (see the inventory)" % ndiv)
        return 0
    d, c = set(derived), set(committed)
    for r in sorted(d - c):
        sys.stderr.write("  not in the committed inventory: %s\n" % r)
    for r in sorted(c - d):
        sys.stderr.write("  in the committed inventory but no longer derived: %s\n" % r)
    die("firmware inventory drift: %d new row(s), %d stale row(s).\n"
        "     Either a pin changed or the curation policy did. Regenerate the inventory,\n"
        "     read the diff, and commit it deliberately."
        % (len(d - c), len(c - d)))


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)

    q = sub.add_parser("required")
    q.add_argument("--kernel-src", required=True)
    q.set_defaults(fn=cmd_required)

    q = sub.add_parser("select")
    q.add_argument("--upstream", required=True)
    q.set_defaults(fn=cmd_select)

    q = sub.add_parser("inventory")
    q.add_argument("--kernel-src", required=True)
    q.add_argument("--upstream", required=True)
    q.add_argument("--out")
    q.set_defaults(fn=cmd_inventory)

    q = sub.add_parser("verify")
    q.add_argument("--kernel-src", required=True)
    q.add_argument("--upstream", required=True)
    q.add_argument("--inventory", required=True)
    q.set_defaults(fn=cmd_verify)

    a = p.parse_args()
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main())