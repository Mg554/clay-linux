# clay-repo-server

The CLAY package repository. One binary, no database: a directory of signed
`.clay` packages plus a `sha256` index built from that directory on every
change.

- source: `main.go` (server, routing, upload path), `repo.go` (versions,
  filenames, the manifest inside a package, Ed25519 verification)
- tests: `go test ./...` in this directory (36 tests)
- gate: `bash scripts/verify-repo.sh` from the project root (40 checks)

    go build -o clay-repo-server . && ./clay-repo-server

## Endpoints

| method | path              | what it does                                       |
|--------|-------------------|----------------------------------------------------|
| GET    | `/health`         | liveness, and the effective limits and timeouts     |
| GET    | `/index.txt`      | the index `clay-pkg` consumes, one package per line  |
| GET    | `/packages`       | the same index as JSON                               |
| GET    | `/packages/<file>`| one `.clay` or its `.clay.sig`                       |
| POST   | `/api/upload`     | publish a `.clay` and its `.sig` (authenticated)     |

`/api/upload` takes a multipart form with a `package` part and a `signature`
part, in either order, and answers with JSON.

    curl -H "Authorization: Bearer $CLAY_REPO_API_KEY" \
         -F "package=@foo-1.0-x86_64.clay" \
         -F "signature=@foo-1.0-x86_64.clay.sig" \
         http://127.0.0.1:8080/api/upload

## Configuration

| variable                 | default                     | meaning |
|--------------------------|-----------------------------|---------|
| `CLAY_REPO_ADDR`         | `127.0.0.1:8080`            | listen address. Loopback by default: this server has no TLS of its own unless configured, so binding it to a public interface is a decision an operator makes on purpose. |
| `CLAY_REPO_PKGS`         | `/var/lib/clay/repo`        | the repository directory |
| `CLAY_REPO_API_KEY`      | *empty*                     | the Bearer token for `POST /api/upload`. **Required** unless read-only. |
| `CLAY_REPO_READONLY`     | `false`                     | `true` serves the repository and refuses every upload with 403 |
| `CLAY_REPO_TRUSTED_KEYS` | `/usr/lib/clay/trusted-keys`| the `*.pub` keyring uploads are verified against — the same directory `clay-pkg` and `clay-install` trust |
| `CLAY_REPO_MAX_UPLOAD`   | `536870912` (512 MiB)       | ceiling on one upload request body; over it the answer is 413 |
| `CLAY_REPO_PUBLIC_URL`   | *empty*                     | makes index field 7 absolute (`<value>/packages/<file>`) instead of base-relative |
| `CLAY_REPO_TLS_CERT` / `CLAY_REPO_TLS_KEY` | *empty*      | serve HTTPS directly. See **TLS** below for the supported deployment. |
| `CLAY_REPO_READ_HEADER_TIMEOUT` | `10s`               | slowloris guard: a connection whose headers never finish is dropped |
| `CLAY_REPO_READ_TIMEOUT` | `300s`                      | must exceed the slowest legitimate upload; at the default ceiling that is still ~1.7 MB/s |
| `CLAY_REPO_WRITE_TIMEOUT` | `600s`                     | the 200 is not sent until a 512 MiB body is read and verified |
| `CLAY_REPO_IDLE_TIMEOUT` | `120s`                      | keep-alive connections |

`/health` publishes the values the server is actually using, so a gate or a
monitor can check them instead of trusting this table:

    $ curl -s http://127.0.0.1:8080/health
    {"max_upload_bytes":536870912,"packages":144,"readonly":false,"status":"ok",
     "timeouts_seconds":{"idle":120,"read":300,"read_header":10,"write":600},
     "trusted_keys":1,"url_style":"base-relative"}

## What it refuses, and why

* **No API key, no server.** An empty `CLAY_REPO_API_KEY` on a server that can
  write is a startup refusal, not a warning: the pre-M5 server skipped
  authentication entirely when the key was empty and the key defaulted to
  empty, so an unconfigured instance accepted anonymous uploads and
  overwrites. `CLAY_REPO_READONLY=true` is the only configuration allowed
  without a key, and a read-only server cannot write at all.
* **No keyring, no server.** Same reasoning for
  `CLAY_REPO_TRUSTED_KEYS`: a writable server with an empty or missing
  keyring could never accept a verifiable upload.
* **An unsigned upload: 400.** Every upload is verified before anything is
  published, against the keyring, with the same scheme `scripts/mkpkg.sh`
  signs and `clay-pkg` and `clay-install` verify: raw Ed25519 over the byte
  string `clay-package-v1 <sha256 of the .clay file>`, no trailing newline.
  An empty signature, a signature of the wrong length, a corrupted signature,
  a package altered after signing and a signature by a key CLAY does not
  trust are all 400, and the temp file is removed.
* **An upload bigger than the ceiling: 413.** `http.MaxBytesReader` on the
  body, so the limit is enforced by the transport rather than by a memory
  hint. The default 512 MiB is the smallest round number above the largest
  package CLAY builds (`gcc-15.3.0-x86_64.clay`, 395,648,400 bytes measured).
* **An existing name-version: 409.** This server never overwrites a
  published version. Publish a new version instead.
* **A filename that is not `<name>-<version>-<arch>.clay`: 400**, and the raw
  `Content-Disposition` filename is checked for traversal rather than relying
  on Go's `filepath.Base`.

Every refusal happens before anything is published, so a refused upload
leaves the repository directory byte-for-byte as it found it.

## Atomicity

An upload is streamed into a temp file in the destination directory, hashed
on the way, fsynced, verified, and only then published by `link(2)`:

    <packages>/.clay-upload-partXXXX   <- streamed, hashed, fsynced
    <packages>/<name>-<ver>-<arch>.clay.sig   <- link(2), the signature first
    <packages>/<name>-<ver>-<arch>.clay        <- link(2)

`link(2)` rather than `rename(2)` because `rename` replaces its target, which
is the overwrite this server must not perform, and because it has no portable
"fail if the target exists" flag. Both paths are in the same directory, so the
link is always on one filesystem. The signature is published before the
package: a package without its signature is a package a client cannot install
and an operator cannot tell apart from a good one, while a signature without
its package is inert. If the package then fails to publish, the signature
published a moment earlier is removed again. The directory is fsynced after
the link.

Temp files start with `.`, the download handler refuses dotfiles, and the
index ignores them, so a half-written package is never reachable. A temp file
left behind by a kill mid-upload is removed at the next startup once it is
more than 24 hours old.

## The index, and the contract with clay-pkg

One line per package, seven `|`-separated fields:

    name|version|arch|deps|sha256|description|url

- **field 4 (deps)** is read from the package's own `.clay/manifest`, which is
  the only place a dependency list exists — the filename carries name, version
  and arch and nothing else.
- **the newest version wins, compared numerically.** A byte compare ranks
  `9.2` above `10.0` and would advertise the older package.
- **field 7 (url)** is `/packages/<file>` — base-relative, which is what
  `clay-pkg`'s `resolve_url` resolves against the base of the repository the
  index came from. Set `CLAY_REPO_PUBLIC_URL` to publish absolute URLs
  instead. `clay-pkg` then fetches `<field 7>.sig` beside the package, so the
  signature must sit at that path; it does.

`|` and newlines are stripped from every field. The index has no escaping, so
a `|` inside a description would shift every later field of every later row.

## TLS

**Terminate TLS at a reverse proxy.** The server speaks plain HTTP and is
built to be reachable only from the proxy. That keeps one implementation of
the certificate handling in one place, lets the certificate be rotated
without restarting the repository, and means this static binary never handles
a private key.

Bind the server to loopback and let the proxy be the only thing that can reach
it (`CLAY_REPO_ADDR=127.0.0.1:8080`, which is the default). A minimal nginx
front end:

```nginx
server {
    listen 443 ssl;
    server_name repo.example.org;

    ssl_certificate     /etc/ssl/repo.crt;
    ssl_certificate_key /etc/ssl/repo.key;

    # The upload ceiling is the server's (CLAY_REPO_MAX_UPLOAD, default 512 MiB).
    # The proxy must not impose a smaller one or the largest package cannot be
    # published, and the proxy's limit must not be larger than the server's or
    # the 413 comes from the wrong place.
    client_max_body_size 512m;

    # Longer than CLAY_REPO_READ_TIMEOUT, or the proxy gives up before the
    # server does.
    proxy_read_timeout   600s;
    proxy_send_timeout   600s;

    # Do not buffer the request: the server streams the body straight into the
    # repository directory and never holds it in memory.
    proxy_request_buffering off;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host              $host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Two things the proxy must not do:

- **do not strip the `Authorization` header** — it is the only thing standing
  between an anonymous request and a published package;
- **do not retry a `POST /api/upload`** against another upstream. A timed-out
  upload may already have been published, and the retry then gets the 409 that
  is the whole point of the no-overwrite rule.

If the deployment genuinely cannot have a proxy in front, set
`CLAY_REPO_TLS_CERT` and `CLAY_REPO_TLS_KEY` and the server terminates HTTPS
itself. That path exists and is not exercised by any gate here, which is
reason enough to prefer the proxy.

## Keys

The keyring is a directory of PEM `*.pub` files. Only Ed25519 keys are
accepted; anything else is refused loudly at startup rather than skipped,
because a keyring the server and the client read differently is worse than no
keyring.

To revoke a key, remove its `.pub` from the directory and restart: no package
signed by it can be uploaded afterwards. Packages already published stay
published — an index that silently drops entries is a downgrade vector — so
revocation is a decision for the operator to make, not something this server
does for them.

## Runtime requirements

`xz` on `PATH`. Reading a package's manifest means decompressing the package,
because `mkpkg.sh` writes the manifest as the **last** member of the archive,
after the payload. There is no xz decoder in the Go standard library and this
project takes no new dependency to add one, so the server execs `xz -dc` —
the same thing `clay-pkg` and `clay-install` already do. `xz` is a CLAY
package (`packages/xz-*`).

Measured cost, because it is not free: `packages/gcc-15.3.0-x86_64.clay` is
395,648,400 bytes compressed and 1,686,999,040 bytes decompressed, and reading
one manifest from it takes 32 s. Manifests are therefore cached per file, keyed
by size and mtime, so the cost is paid once per package per server run rather
than once per upload. A cold index build over the whole 892 MB, 144-package
build output directory takes minutes; a rebuild after an upload is seconds.