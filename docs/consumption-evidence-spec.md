# F.33 Consumption Evidence Specification

Governed by `docs/testing-principles.md` §0: evidence is part of the product.
This document specifies what the F.33 instrumentation records and, equally
important, what it does not.

---

## 1. What counts as consumption

**A consumption event is recorded when, and only when, `unpack()` in
`chroot-pkg-all.sh` has successfully extracted a source archive.**

The measured act is the extraction of `/sources/$<tarball>`. Not a declaration, not
a download, not a pin row. `docs/versions.md` records what the project *intends* to
build from; this evidence records what the build *actually read*.

**Not consumption:**

- an archive present in `sources/` but never unpacked;
- an archive declared in `docs/versions.md` but absent from disk;
- an in-tree package (`clay-init`, `clay-splash`, `clay-privdrop`, `clay-busd`),
  which compiles from `/src/<name>/*.c` and never enters `unpack()`.

F.30's 146/146 result is a **declared-versus-local-file** match. It establishes
input identity only. It is never copied into a consumption record.

## 2. Hashing and size semantics

| Field | Object it covers |
|---|---|
| `sha256_before_consumption` | The exact archive bytes, hashed immediately before the extractor reads them |
| `sha256_after_consumption` | The same file, hashed again after extraction completes |
| `observed_sha256` | Equal to the before-digest when the two agree; the literal `"UNKNOWN"` when they do not |
| `size_bytes` | Byte length of the same archive |

The digest is **measured here**, not copied from a pin table. Comparing a pin to a
pin would prove nothing.

Double hashing is deliberate: it detects a source mutated during the operation.
The cost is one extra sequential read per archive.

`size_bytes` is emitted as a JSON **string** (not a bare number) so the literal
`UNKNOWN` is representable. An unquoted `UNKNOWN` would be invalid JSON and the
entire record would fail to parse silently — a defect this phase's own test caught.

## 3. In-tree and generated source treatment

In-tree packages **never call `unpack()`**, so they produce **no consumption
record at all**. This is the correct outcome:

- no archive digest is invented for a package that consumed no archive;
- absence of a record is not a failure — it means "this package is not built from
  a source archive";
- it is **not** a claim of completeness for in-tree packages. Their input identity
  is still unrecorded, which remains open work.

No `source_category` other than `source_archive` is emitted by this phase.

## 4. Record emission timing

1. hash the archive — if this fails, **refuse to consume** and abort;
2. capture the byte size;
3. perform the original extraction, unchanged;
4. if extraction failed, record **nothing** and propagate its return code;
5. hash the archive again;
6. write the record atomically (temp file, then `rename`);
7. if the pre and post digests differ, record
   `CHANGED_DURING_CONSUMPTION` with `observed_sha256: UNKNOWN` and abort.

**A record exists only after successful consumption.** A failed or incomplete
consumption produces no record, never a success record.

Records are written to `/build/consumption/NNNN-<tarball>.json`, one per event,
numbered by `CLAY_CONSUM_SEQ` within a run, and carry a `run_id`. A repeated
archive yields **two** records with distinct sequence numbers — duplicates stay
distinguishable, which matters because `systemd-257.13.tar.gz` is genuinely
unpacked twice (lines 2009 and 2111).

Atomic `rename` means a reader never observes a half-written record.

## 5. Package context

`package_context` is recorded **only** when the enclosing helper actually knows it
(`auto`, `meson_`, `cmake_` set `CLAY_PKG_CTX` immediately before `unpack` and
clear it immediately after). At the ~52 bare top-level call sites it is recorded
as a structured `UNKNOWN` with a reason.

Deliberately **not** done: inferring the package from the tarball name. That is
attribution by guesswork, and it is how the earlier `clay-init` claim went wrong.

## 6. Failure behaviour

| Situation | Behaviour | Rationale |
|---|---|---|
| Archive missing | pre-hash fails → `FAIL:` message, return 1, **no record** | an unidentifiable source must not be consumed |
| Archive unreadable | same as missing | same |
| Hashing fails | same | never convert a hash failure to success (T6) |
| Extraction fails | no record, original return code propagated | existing `set -e` semantics unchanged |
| Source changes mid-operation | `CHANGED_DURING_CONSUMPTION` record, `observed_sha256: UNKNOWN`, return 1 (T12) | the consumed bytes are not the recorded bytes |
| Evidence destination unusable | `FAIL: cannot create/write consumption evidence`, return 1 (T7) | see below |
| Partial sidecar write | impossible by construction (`temp` + `rename`); a failed `rename` is fatal | a truncated record must not be read as complete |

### Why evidence failure is FATAL here

This is the strictest behaviour, and it is a deliberate change to existing
semantics: **a build that previously succeeded can now fail** if the evidence
destination is unwritable.

That trade is intentional. The F.29–F.31 finding is precisely that evidence was
*silently absent* across 144 packages. Making evidence failure non-fatal would
reproduce the exact defect this phase exists to close, and a missing record is
indistinguishable from a build that never ran. Failing loudly is the only option
that does not manufacture a false negative later.

Consequence accepted: this is a new failure mode for the build. It is bounded —
it fires only when `/build` is unwritable, which would break the build anyway.

**No existing source verification was weakened.** `fetch-sources.sh` still pins at
download and fails on mismatch. The new pre-hash adds an independent check at
consumption; it replaces nothing.

## 7. Known trust limitations

Stated in the code, in the diff, and here:

1. **This is not an attestation.** The record is emitted by the build process. It
   is a claim *by* the build.
2. **It does not make the host trustworthy.** A compromised host can emit a
   perfectly self-consistent false record.
3. **It cannot retroactively cover the 144 existing packages.** Nothing here
   changes their status.
4. **A pin is still not a consumption.** F.30's 146/146 remains declaration
   evidence only.
5. **No source revision, no toolchain identity, no invocation-to-artifact binding.**
   Those remain unimplemented (F.32 design; not authorized here).
6. **Package context is UNKNOWN at most call sites** — honestly, not inferred.
7. **The PACKED digest is artifact identity, not reproducibility.** `tar -cJf`
   means the compressor determines the bytes.
8. **No environment or secret is recorded.** `run_id` derives from the driver's own
   bytes plus the shell pid. An environment dump could carry credentials.
9. **Key custody is unchanged and remains a trust concern.** `mkpkg.sh:84` reads
   the private release key inside the packer. Documented in F.32; explicitly out
   of scope here.

## 8. Verification

This document is the specification. The test matrix that exercises it —
`build/scratch/phaseF33/test-matrix.csv` — is **local, non-versioned supporting
evidence**: it is not in the repository, and its per-row evidence references
point into ignored `build/scratch/` paths that a reviewer who clones this tree
cannot resolve. Its PASS rows were produced against synthetic fixtures in a
bubblewrap namespace, not against an end-to-end `chroot-pkg-all.sh` run. It is
cited for provenance, not as verification a reviewer can reproduce from here.

A verifier for these records is **not** implemented — that is later work, and no
record produced by this phase should be read as verified.