#!/usr/bin/env python3
"""Prove the CLAY documentation graph is coherent.

Creating docs/testing-principles.md is not the deliverable. A file that exists proves nothing.
What has to be demonstrated is:

  1. LINK INTEGRITY   every relative markdown link in every doc resolves to a real file
  2. NO BROKEN ANCHORS links that point at a heading which does not exist
  3. BIDIRECTIONAL    each governed doc points AT the principles, and the principles point BACK,
                      so the reference is reachable from either direction
  4. NO CONFLICT      the governing rules are stated in ONE place. A second doc restating a rule
                      in different words is a conflict waiting to diverge, and is reported
  5. NO STRAY FORMAT  a governance block injected mid-table or inside a fenced code block has
                      corrupted the document without changing any link
  6. ORPHANS          a doc that exists but is referenced by nothing is unreachable, and a
                      governance reference nothing points back to is not actually a reference

Exit code 0 only if all six hold.
"""
import os
import re
import sys

# Root is overridable so the checker itself can be tested against a deliberately broken copy.
# A validator that has only ever returned PASS is indistinguishable from one that does not work.
ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else "/mnt/WD/testproject"
PRINCIPLES = "docs/testing-principles.md"

# Docs that must be governed by, and must link to, the principles.
GOVERNED = [
    "docs/release-readiness-matrix.md",
    "docs/hardware-validation-plan.md",
    "docs/security-audit.md",
    "docs/failure-recovery-matrix.md",
    "docs/module-loader-investigation.md",
    "CONTRIBUTING.md",
]

# Phrases that indicate a doc is RESTATING a governing rule rather than referring to it. The
# principles document defines them; elsewhere they are a divergence risk. Prose that quotes a
# principle in order to explain a decision is legitimate and is whitelisted per file below.
RULE_MARKERS = [
    "never treat file existence as service readiness",
    "never treat process existence as service health",
    "never treat command exit status as kernel success",
    "missing evidence is unknown",
    "a single observation is not a benchmark",
    "single-sample observation",
    "falsifiable failure path",
    "a test must assert the actual contract",
    "evidence is part of the product",
]

problems = []
notes = []


def md_files():
    out = []
    for dirpath, dirnames, filenames in os.walk(ROOT):
        # Scope. rootfs/ holds VENDORED third-party documentation (libsndfile, pkgconf,
        # tllist and others) whose links were never ours to maintain; flagging them would bury
        # the real findings in hundreds of third-party defects. docs/, the repository root and
        # scripts/ are the documentation this project owns and is answerable for.
        dirnames[:] = [d for d in dirnames
                       if d not in (".git", "node_modules", "sources", "packages", "build",
                                    "rehearsal-v0.1.0", "toolchain", "rootfs")]
        for f in filenames:
            if f.endswith(".md"):
                out.append(os.path.relpath(os.path.join(dirpath, f), ROOT))
    return sorted(out)


def headings(text):
    return set(re.findall(r"(?m)^#{1,6}\s+(.*)$", text))


def slug(h):
    s = h.strip().lower()
    s = re.sub(r"[^\w\s-]", "", s)
    return re.sub(r"[\s_]+", "-", s).strip("-")


files = md_files()
notes.append(f"markdown files in scope: {len(files)}")

# ---- 1/2. link integrity + anchors -------------------------------------------------
LINK = re.compile(r"\[([^\]]*)\]\(([^)]+)\)")
nlinks = 0
for rel in files:
    path = os.path.join(ROOT, rel)
    text = open(path, encoding="utf-8", errors="replace").read()
    body = text
    # ignore links inside fenced code blocks: they are examples, not references
    for m in re.finditer(r"(?ms)^```.*?^```", text):
        body = body.replace(m.group(0), "")
    for label, target in LINK.findall(body):
        if target.startswith(("http://", "https://", "mailto:", "#!")):
            continue
        nlinks += 1
        filepart, _, anchor = target.partition("#")
        if filepart:
            resolved = os.path.normpath(os.path.join(os.path.dirname(path), filepart))
            if not os.path.exists(resolved):
                problems.append(f"LINK BROKEN  {rel} -> {target}")
                continue
        if anchor and filepart:
            tgt = open(resolved, encoding="utf-8", errors="replace").read()
            if slug(anchor) not in {slug(h) for h in headings(tgt)}:
                problems.append(f"ANCHOR BROKEN  {rel} -> {target}")
        elif anchor and not filepart:
            if slug(anchor) not in {slug(h) for h in headings(text)}:
                problems.append(f"ANCHOR BROKEN  {rel} -> #{anchor}")
notes.append(f"relative links checked: {nlinks}")

# ---- 3. bidirectionality ----------------------------------------------------------
princ_path = os.path.join(ROOT, PRINCIPLES)
princ = open(princ_path, encoding="utf-8").read()
if PRINCIPLES not in files:
    problems.append(f"PRINCIPLES MISSING  {PRINCIPLES} does not exist")

for rel in GOVERNED:
    if rel not in files:
        problems.append(f"GOVERNED DOC MISSING  {rel}")
        continue
    t = open(os.path.join(ROOT, rel), encoding="utf-8").read()
    if "testing-principles.md" not in t:
        problems.append(f"NO REFERENCE  {rel} does not link to {PRINCIPLES}")

# the principles must link back to each governed doc (as ../CONTRIBUTING.md from docs/)
for rel in GOVERNED:
    want = os.path.relpath(rel, "docs")
    if f"({want})" not in princ:
        problems.append(f"NO BACKLINK  {PRINCIPLES} does not link to {rel} (expected ({want}))")

# ---- 4. conflicting restatement of the rules ---------------------------------------
restated = 0
for rel in files:
    if rel == PRINCIPLES:
        continue
    low = open(os.path.join(ROOT, rel), encoding="utf-8", errors="replace").read().lower()
    hits = [m for m in RULE_MARKERS if m in low]
    if hits:
        restated += 1
        problems.append(
            f"RULE RESTATED OUTSIDE PRINCIPLES  {rel} contains: {hits[:3]}"
            "  -> refer to docs/testing-principles.md instead of restating"
        )
notes.append(f"docs restating governing rules outside the principles: {restated}")

# ---- 5. stray format: governance block inside a fence or a table row ----------------
for rel in GOVERNED:
    path = os.path.join(ROOT, rel)
    lines = open(path, encoding="utf-8").read().split("\n")
    infence = False
    for n, l in enumerate(lines, 1):
        if l.startswith("```"):
            infence = not infence
        if "testing-principles.md" in l and infence:
            # A reference inside a fence is an EXAMPLE, not a reference -- it cannot be
            # followed, so it does not count toward coherence and would be misleading.
            problems.append(f"REFERENCE INSIDE CODE FENCE  {rel}:{n}")

# Every governed doc must carry the actual governance block -- a blockquote that points at the
# principles and states that local wording does not restate them. CONTRIBUTING.md is exempt: it
# IS the entry point, so it cites the principles in prose and in its own link table, which is
# correct rather than defective.
BLOCKED_DOCS = [d for d in GOVERNED if d != "CONTRIBUTING.md"]
for rel in BLOCKED_DOCS:
    t = open(os.path.join(ROOT, rel), encoding="utf-8").read()
    has_block = bool(re.search(
        r"(?m)^> .*Governing document\..*$", t))
    if not has_block:
        problems.append(
            f"NO GOVERNANCE BLOCK  {rel} links the principles but carries no blockquote "
            "declaring it governing")
    if re.search(r"(?m)^\|.*testing-principles\.md", t):
        problems.append(f"GOVERNANCE BLOCK INSIDE TABLE ROW  {rel}")

# ---- 6. orphans --------------------------------------------------------------------
referenced = set()
for rel in files:
    t = open(os.path.join(ROOT, rel), encoding="utf-8").read()
    for _, target in LINK.findall(t):
        if target.startswith(("http", "mailto")):
            continue
        referenced.add(os.path.normpath(
            os.path.join(os.path.dirname(rel), target.partition("#")[0])))
audit_docs = [f for f in files
              if os.path.basename(f) in ("security-audit.md", "release-readiness-matrix.md",
                                        "hardware-validation-plan.md",
                                        "failure-recovery-matrix.md",
                                        "module-loader-investigation.md")]
orphans = [f for f in audit_docs if f not in referenced]
for o in orphans:
    problems.append(f"ORPHAN  {o} is not linked from any document")

# ---- report -----------------------------------------------------------------------
print("=" * 78)
print("  CLAY DOCUMENTATION GRAPH COHERENCE CHECK")
print("=" * 78)
for n in notes:
    print(f"  {n}")
print(f"  governed documents: {len(GOVERNED)}")
print()
if problems:
    print(f"  RESULT: FAIL -- {len(problems)} problem(s)")
    for p in problems:
        print(f"    - {p}")
    sys.exit(1)
print("  RESULT: PASS")
print("    link integrity ....... OK")
print("    anchors .............. OK")
print("    bidirectionality ..... OK")
print("    single source of rules OK")
print("    document structure ... OK")
print("    reachability ......... OK")
print()
print("  The principles are reachable from every governed document and link back to each one.")
print("  No document restates a governing rule, so there is no second wording to drift.")
sys.exit(0)
