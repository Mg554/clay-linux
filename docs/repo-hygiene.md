# Repository Hygiene Assessment — `rehearsal-v0.1.0/`

**Status:** assessed. **Nothing deleted. Nothing modified.** The tree is left exactly as found.

Date: 2026-10-05

Governing rules: [`testing-principles.md`](testing-principles.md) — in particular §10.3
(record retractions and dispositions rather than acting unilaterally) and §11.4 (name what was
not done).

---

## 1. The five questions

### 1.1 Does anything reference it?

**No.** No script, doc or configuration depends on it.

| Reference found | Nature |
|---|---|
| `.gitignore:23` — `/rehearsal-v0.1.0/` | **Deliberately excluded from version control** |
| `scripts/build-all.sh:3` — "*the v0.1.0 rehearsal runs it in a clean checkout*" | Prose describing the rehearsal, not a dependency on the directory |
| `README.md:243` — "**CLAY v0.1.0 released** — reproducible from clean checkout" | A release claim the tree substantiates |
| `docs/security-audit.md:185`, `docs/release-readiness-matrix.md:132` | This project's own notes flagging it as clutter |

Unrelated lexical matches (`RehearsalMark` in `pygments`, a LilyPond symbol) are noise.

### 1.2 Does it have recovery or debugging value?

**Its git history does not.** This is the decisive finding.

```
rehearsal HEAD:  a73581a  2026-09-20  "Phase 5: fix build-all.sh arg-passing..."
commits:         27
tracked files:   56
origin:          /mnt/WD/testproject
main repo HEAD:  ee8faa5  2026-10-05
```

It is a **clone of this repository**, and its HEAD commit **exists in the main repo**. Nothing in
its history is unique, and nothing would be lost by discarding the clone. It is not a backup.

**Its build output has arguable value, and one item has real evidential value:**

| Path | Size | Nature | Unique? |
|---|---|---|---|
| `build/` | 34 GB | Intermediate build trees | No — reproducible via `scripts/build-all.sh` |
| `rootfs/` | 4.2 GB | Build output | No |
| `toolchain/` | 3.8 GB | Build output | No |
| `packages/` | 510 MB | 31 `.clay` packages | No — superseded by the current 144 |
| `sources/` | 431 MB | Upstream tarballs | No — re-fetchable, checksum-verified by `fetch-sources.sh` |
| `scripts/`, `docs/` | 388 KB | Tracked source | No — identical to the main repo at that commit |
| `build-all.log` | 36 MB | Build log | **Yes — the only unbacked artifact** |

`git status` shows exactly one entry, `?? build-all.log`. There are **no uncommitted source
changes** — nothing anyone hand-wrote inside that tree is at risk.

### 1.3 Is it intentionally retained?

**Yes, deliberately — and that intent is recorded in the repository itself.** `.gitignore:23`
excludes it by name, which is a considered decision rather than an accident of a broad pattern.
The tree is the artifact behind a *documented release claim* (README: v0.1.0 reproducible from a
clean checkout). It was kept because it is evidence.

### 1.4 Can it be archived?

**Yes.** Everything except `build-all.log` is either reproducible or already in the main repo.

### 1.5 Can it be safely deleted?

**Yes for 43 GB of it — but only after one action is taken first.**

`build-all.log` is the sole artifact backing the v0.1.0 reproducibility claim in `README.md`.
It is 36 MB against 43 GB, so preserving it costs nothing.

**Action taken (additive, non-destructive):** the log was copied to
[`docs/artifacts/v0.1.0-build-all.log`](artifacts/v0.1.0-build-all.log). The 43 GB tree was
**not** touched. This inverts the risk: the evidence is now inside the repository and the
directory can be reclaimed whenever you choose, without losing the claim's support.

---

## 2. Disposition

| Item | Disposition | Rationale |
|---|---|---|
| `build-all.log` (36 MB) | **Preserved in-repo** at `docs/artifacts/` | Only unbacked evidence; backs a README release claim |
| `build/`, `rootfs/`, `toolchain/`, `packages/`, `sources/` (43 GB) | **Safe to archive or delete** | Reproducible, or already present in the main repo |
| `.git/` inside the tree | **Safe to delete** | Clone of this repo; HEAD exists in main; `origin` points back here |
| The directory itself | **Left untouched** | Deletion is your decision, not an agent's |

### If you decide to reclaim the space

```sh
# 1. Confirm the rehearsal's git history is genuinely redundant before removing anything.
git -C rehearsal-v0.1.0 rev-parse HEAD
git -C . cat-file -e "$(git -C rehearsal-v0.1.0 rev-parse HEAD)" && echo "history is in this repo: safe"

# 2. Confirm the only untracked file is the log now preserved in-repo.
git -C rehearsal-v0.1.0 status --porcelain      # expect exactly: ?? build-all.log

# 3. Confirm the preserved log is intact and non-empty.
ls -l docs/artifacts/v0.1.0-build-all.log

# 4. THEN reclaim. Prefer archiving over deleting if the disk allows it.
#    mv rehearsal-v0.1.0 /mnt/other-volume/rehearsal-v0.1.0   # reversible
#    rm -rf rehearsal-v0.1.0                                  # irreversible
```

Steps 1–3 are verification, not ceremony. Each one exists because this project has already
destroyed evidence by acting on an assumption: a boot log was read from a **pre-boot** snapshot,
so a marker that existed was reported absent.

---

## 3. The underlying observation

This is not really a hygiene problem. It is a **provenance** problem, and it is worth naming
because it will recur:

CLAY's release claims rest on build trees that live outside version control and are excluded by
`.gitignore`. That is a defensible choice for 43 GB of build output — but it means **no
version-controlled artifact substantiates a release claim**. The `README.md` entry asserting
v0.1.0 reproducibility currently rests on a directory that git deliberately ignores.

The durable fix is not about disk space. It is to make release evidence version-controlled:
`verify-all.sh` output, `build-all.log`, and the package manifest with hashes should be captured
into `docs/artifacts/` for each release, so a claim in `README.md` can be checked by anyone who
clones the repository.

That is a recommendation, not work authorised by this phase.

---

## 4. Related

- [`testing-principles.md`](testing-principles.md) — §8 on evidence durability
- [`release-readiness-matrix.md`](release-readiness-matrix.md) — the earlier note flagging this
  directory, now superseded by this assessment
- [`security-audit.md`](security-audit.md) — §7 lists the tree's contents as out of scope for the
  audit; still true
