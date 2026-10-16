// clay-repo-server — the package repository HTTP server.
//
// WHAT THIS SERVES
//
//	GET  /health                     liveness + the effective limits
//	GET  /index.txt                  the index clay-pkg consumes (see writeIndexTxt)
//	GET  /packages                   the same index as JSON
//	GET  /packages/<file>            a .clay or its .clay.sig
//	POST /api/upload                 publish a .clay + its .sig (authenticated)
//
// THE CONTRACT WITH clay-pkg (agreed in M4, kept here)
// clay-pkg downloads the package named by field 7 of an index row and then fetches
// "<field 7>.sig". So field 7 must be either an absolute URL or a path that resolves against
// the base of the repository the index came from. The default is base-relative
// ("/packages/<file>") because that is what M4's gate asserts against this server; set
// CLAY_REPO_PUBLIC_URL to publish absolute URLs instead (e.g. https://repo.example.org).
// Dots in a description are not escaped, so a description containing '|' or a newline would
// corrupt the row for every later package; descriptions are therefore single-line and
// pipe-free (sanitised in rebuildIndex).
//
// WHY THE HARDENING IS HERE (docs/REVIEW-DIAGNOSIS.md H-2)
// The pre-M5 server let an empty API key skip authentication entirely, had no request size
// limit, no server timeouts, wrote packages with os.Create (a concurrent download could read a
// torn file), silently overwrote an existing name/version, and never looked at a signature.
// Each of those is a fix below, with the measurement that justifies the constant.
package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"mime/multipart"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gorilla/handlers"
	"github.com/gorilla/mux"
)

const (
	// sigMessagePrefix is the exact prefix of what mkpkg.sh signs: the byte string
	// "clay-package-v1 <sha256 of the .clay file>" with NO trailing newline. clay-pkg and
	// clay-install build the same string, so this is the same scheme rather than a similar
	// one — a second scheme would be a second answer to "what is signed".
	sigMessagePrefix = "clay-package-v1 "

	// defaultMaxUploadBytes is 512 MiB. MEASURED: the largest package in packages/ is
	// packages/gcc-15.3.0-x86_64.clay at 395,648,400 bytes, so 512 MiB accepts every package
	// CLAY builds with 141 MB (35 %) left for the multipart envelope and the 64-byte .sig.
	// A limit below the largest package would mean gcc can never be published.
	defaultMaxUploadBytes int64 = 512 << 20

	// maxSignatureBytes bounds the signature part. An Ed25519 detached signature is 64 bytes;
	// 8 KiB is generous and still bounded. The signature is the only part held in memory.
	maxSignatureBytes = 8 << 10

	// maxManifestBytes bounds the .clay/manifest member read out of an archive.
	maxManifestBytes = 8 << 20

	// tempSuffix marks the in-progress upload files. They live in the packages directory so
	// that the publish step is a same-filesystem operation, and they start with '.' so the
	// download handler (and the index) can never see one: a half-written package must not be
	// reachable.
	tempSuffix = ".clay-upload-"

	// staleTempAge is how long an abandoned temp file is kept before startup removes it. It is
	// deliberately long: the only way such a file survives is a kill mid-upload, and removing a
	// temp file that another server instance is actively writing would truncate its upload.
	staleTempAge = 24 * time.Hour
)

// ---------------------------------------------------------------------------
// configuration

type Config struct {
	Addr        string
	PackagesDir string
	APIKey      string
	TLSCert     string
	TLSKey      string
	ReadOnly    bool

	// TrustedKeysDir holds the *.pub files uploads are verified against. Same directory
	// clay-pkg and clay-install trust (/usr/lib/clay/trusted-keys), so a package the client
	// would accept is a package the server accepts.
	TrustedKeysDir string

	// MaxUploadBytes is the ceiling on one upload request body.
	MaxUploadBytes int64

	// PublicURL, when set, makes index field 7 absolute ("<PublicURL>/packages/<file>").
	// Empty means base-relative, which is what clay-pkg resolves against the repo base.
	PublicURL string

	ReadHeaderTimeout time.Duration
	ReadTimeout       time.Duration
	WriteTimeout      time.Duration
	IdleTimeout       time.Duration
}

type PackageInfo struct {
	Name        string `json:"name"`
	Version     string `json:"version"`
	Arch        string `json:"arch"`
	Deps        string `json:"deps"`
	SHA256      string `json:"sha256"`
	Description string `json:"description"`
	URL         string `json:"url"`
	Size        int64  `json:"size"`
	ModTime     string `json:"mod_time"`
}

// Manifest is the subset of ./.clay/manifest inside a package that the index needs. Deps come
// from here rather than from the filename because that is the only place they exist: the
// filename carries name, version and arch, and nothing else.
type Manifest struct {
	Name    string
	Version string
	Arch    string
	Depends string
}

func configFromEnv() Config {
	return Config{
		Addr:        getEnv("CLAY_REPO_ADDR", "127.0.0.1:8080"),
		PackagesDir: getEnv("CLAY_REPO_PKGS", "/var/lib/clay/repo"),
		APIKey:      os.Getenv("CLAY_REPO_API_KEY"),
		TLSCert:     getEnv("CLAY_REPO_TLS_CERT", ""),
		TLSKey:      getEnv("CLAY_REPO_TLS_KEY", ""),
		ReadOnly:    getEnv("CLAY_REPO_READONLY", "false") == "true",

		TrustedKeysDir: getEnv("CLAY_REPO_TRUSTED_KEYS", "/usr/lib/clay/trusted-keys"),
		MaxUploadBytes: envBytes("CLAY_REPO_MAX_UPLOAD", defaultMaxUploadBytes),
		PublicURL:      strings.TrimRight(getEnv("CLAY_REPO_PUBLIC_URL", ""), "/"),

		// MEASURED, not guessed: the slowest legitimate upload has to fit inside ReadTimeout,
		// and the largest thing uploaded is the 512 MiB limit. At 512 MiB / 300 s the server
		// still accepts ~1.7 MB/s, which is slower than any sane uplink, so 300 s is generous
		// rather than tight. WriteTimeout is longer because the response to a 512 MiB upload is
		// not sent until the whole body has been read and verified. ReadHeaderTimeout is the
		// slowloris guard: a client that opens a connection and dribbles headers is dropped
		// after 10 s while holding no body buffer at all.
		ReadHeaderTimeout: envDuration("CLAY_REPO_READ_HEADER_TIMEOUT", 10*time.Second),
		ReadTimeout:       envDuration("CLAY_REPO_READ_TIMEOUT", 300*time.Second),
		WriteTimeout:      envDuration("CLAY_REPO_WRITE_TIMEOUT", 600*time.Second),
		IdleTimeout:       envDuration("CLAY_REPO_IDLE_TIMEOUT", 120*time.Second),
	}
}

// validateConfig is the startup refusal H-2 asks for. It returns an error instead of calling
// log.Fatalf so that go test can assert it.
func validateConfig(cfg Config) error {
	if cfg.PackagesDir == "" {
		return errors.New("CLAY_REPO_PKGS is empty")
	}
	if cfg.MaxUploadBytes <= 0 {
		return fmt.Errorf("CLAY_REPO_MAX_UPLOAD must be positive, got %d", cfg.MaxUploadBytes)
	}
	if cfg.ReadHeaderTimeout <= 0 || cfg.ReadTimeout <= 0 ||
		cfg.WriteTimeout <= 0 || cfg.IdleTimeout <= 0 {
		return errors.New("every server timeout must be positive; a zero timeout is no timeout")
	}
	if cfg.ReadOnly {
		// Read-only cannot publish, so there is nothing for a key to protect. This is the only
		// configuration in which an empty key is allowed, and it is the ONLY one.
		return nil
	}
	if cfg.APIKey == "" {
		return errors.New(`refusing to start: CLAY_REPO_API_KEY is empty, so POST /api/upload ` +
			`would accept unauthenticated writes. Set CLAY_REPO_API_KEY, or set ` +
			`CLAY_REPO_READONLY=true to publish nothing at all`)
	}
	// A minimum LENGTH is deliberately not enforced: the existing gates and any deployment that
	// already set a shorter key would be refused at startup, and a length rule is policy rather
	// than a fix for one of these defects. The constant-time comparison is what makes the key's
	// length and content unobservable.
	if cfg.TrustedKeysDir == "" {
		return errors.New("refusing to start: CLAY_REPO_TRUSTED_KEYS is empty, so no upload " +
			"could ever be verified")
	}
	n, err := countTrustedKeys(cfg.TrustedKeysDir)
	if err != nil {
		return fmt.Errorf("refusing to start: cannot read the trusted keyring %s: %w",
			cfg.TrustedKeysDir, err)
	}
	if n == 0 {
		return fmt.Errorf("refusing to start: the trusted keyring %s contains no *.pub key, "+
			"so every upload would be rejected; a key delivered beside the packages it signs "+
			"proves nothing", cfg.TrustedKeysDir)
	}
	return nil
}

// ---------------------------------------------------------------------------
// server

type manifestCacheEntry struct {
	size  int64
	mtime time.Time
	man   Manifest
}

type Server struct {
	cfg     Config
	indexMu sync.RWMutex
	index   []PackageInfo

	// manMu guards the manifest cache. Manifests are extracted by decompressing the package
	// (MEASURED: gcc's payload decompresses to 1,686,999,040 bytes and costs 32 s), so the
	// result is cached and invalidated by size + mtime, which is what actually changes when a
	// package file changes.
	manMu sync.Mutex
	man   map[string]manifestCacheEntry
}

func NewServer(cfg Config) *Server {
	s := &Server{cfg: cfg, man: make(map[string]manifestCacheEntry)}
	s.cleanupStaleTemps()
	s.rebuildIndex()
	return s
}

// cleanupStaleTemps removes upload temp files abandoned by a kill mid-upload. Anything younger
// than staleTempAge is left alone: another server instance may be writing it right now.
func (s *Server) cleanupStaleTemps() {
	entries, err := os.ReadDir(s.cfg.PackagesDir)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-staleTempAge)
	n := 0
	for _, e := range entries {
		if e.IsDir() || !strings.Contains(e.Name(), tempSuffix) {
			continue
		}
		info, err := e.Info()
		if err != nil || info.ModTime().After(cutoff) {
			continue
		}
		if err := os.Remove(filepath.Join(s.cfg.PackagesDir, e.Name())); err == nil {
			n++
			log.Printf("removed abandoned upload temp file %s (older than %s)", e.Name(), staleTempAge)
		}
	}
	if n > 0 {
		log.Printf("WARN: %d abandoned upload temp file(s) removed at startup", n)
	}
}

// rebuildIndex re-reads the packages directory. The index keeps the newest version of each
// package name; "newest" is compared NUMERICALLY (see compareVersions) because a string
// compare ranks "9.2" above "10.0".
func (s *Server) rebuildIndex() {
	var pkgs []PackageInfo
	entries, err := os.ReadDir(s.cfg.PackagesDir)
	if err != nil {
		log.Printf("WARN: cannot read packages dir: %v", err)
		s.indexMu.Lock()
		s.index = pkgs
		s.indexMu.Unlock()
		return
	}

	latest := make(map[string]PackageInfo)

	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		name := e.Name()
		if !strings.HasSuffix(name, ".clay") || strings.Contains(name, tempSuffix) {
			continue
		}
		pkgName, ver, arch, ok := parsePackageFilename(name)
		if !ok {
			log.Printf("WARN: skipping %s: not a <name>-<version>-<arch>.clay name", name)
			continue
		}

		path := filepath.Join(s.cfg.PackagesDir, name)
		info, err := os.Stat(path)
		if err != nil {
			continue
		}

		sum, err := sha256File(path)
		if err != nil {
			log.Printf("WARN: skipping %s: %v", name, err)
			continue
		}

		pkg := PackageInfo{
			Name:        pkgName,
			Version:     ver,
			Arch:        arch,
			Deps:        s.manifestFor(path, info).Depends,
			SHA256:      sum,
			Size:        info.Size(),
			ModTime:     info.ModTime().Format(time.RFC3339),
			URL:         s.packageURL(name),
			Description: sanitizeField(fmt.Sprintf("%s %s for %s", pkgName, ver, arch)),
		}

		if existing, ok := latest[pkgName]; !ok || compareVersions(ver, existing.Version) > 0 {
			latest[pkgName] = pkg
		}
	}

	for _, p := range latest {
		pkgs = append(pkgs, p)
	}
	sort.Slice(pkgs, func(i, j int) bool { return pkgs[i].Name < pkgs[j].Name })
	s.indexMu.Lock()
	s.index = pkgs
	s.indexMu.Unlock()
	log.Printf("Index rebuilt: %d packages", len(pkgs))
}

func (s *Server) getIndex() []PackageInfo {
	s.indexMu.RLock()
	defer s.indexMu.RUnlock()
	return s.index
}

// packageURL is index field 7. Base-relative by default (which is what clay-pkg resolves
// against the repository base it fetched the index from); absolute when CLAY_REPO_PUBLIC_URL
// names the public origin.
func (s *Server) packageURL(file string) string {
	return s.cfg.PublicURL + "/packages/" + file
}

// sanitizeField keeps one index row to one line with exactly seven '|'-separated fields. A '|'
// or a newline inside a description would shift every later field of every later row, and the
// index has no escaping. Descriptions are generated from the parsed name/version/arch, all of
// which are validated, so this is a belt-and-braces guard rather than a fix.
func sanitizeField(v string) string {
	v = strings.ReplaceAll(v, "|", "/")
	v = strings.ReplaceAll(v, "\r", " ")
	return strings.ReplaceAll(v, "\n", " ")
}

func (s *Server) writeIndexTxt(w http.ResponseWriter, r *http.Request) {
	pkgs := s.getIndex()
	w.Header().Set("Content-Type", "text/plain")
	for _, p := range pkgs {
		// name|version|arch|deps|sha256|description|url
		fmt.Fprintf(w, "%s|%s|%s|%s|%s|%s|%s\n",
			sanitizeField(p.Name), sanitizeField(p.Version), sanitizeField(p.Arch),
			sanitizeField(p.Deps), p.SHA256, p.Description, p.URL)
	}
}

// authMiddleware rejects anything that is not "Bearer <the configured key>".
func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// validateConfig() guarantees a non-empty key on any server that accepts uploads, so
		// this is not a fail-open branch any more. It is kept only so that a Server built
		// directly in a test cannot be fail-open by accident, and it fails CLOSED.
		if s.cfg.APIKey == "" {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		auth := r.Header.Get("Authorization")
		if !secureEqual(auth, "Bearer "+s.cfg.APIKey) {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r)
	})
}

// secureEqual compares two strings in constant time. Both sides are hashed to a fixed 32-byte
// digest first, because subtle.ConstantTimeCompare returns early when the two inputs have
// DIFFERENT LENGTHS — comparing "Bearer <key>" against a guessed prefix of itself would then
// leak the key's length through the response time. Hashing first makes every comparison the
// same shape regardless of what the client sent.
func secureEqual(a, b string) bool {
	ah := sha256.Sum256([]byte(a))
	bh := sha256.Sum256([]byte(b))
	return subtle.ConstantTimeCompare(ah[:], bh[:]) == 1
}

func isRequestTooLarge(err error) bool {
	var mbe *http.MaxBytesError
	if errors.As(err, &mbe) {
		return true
	}
	// MaxBytesReader's error reaches the handler through the multipart reader and through
	// io.Copy, which on some paths wrap it rather than returning it bare. The string is only a
	// fallback for those paths; the type check above is the authority.
	return err != nil && strings.Contains(err.Error(), "request body too large")
}

func (s *Server) fail(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	http.Error(w, msg, code)
}

// uploadHandler publishes one package. The order of operations is the whole point:
//
//	stream to a temp file in the packages dir, hashing as it goes  (nothing visible yet)
//	verify the Ed25519 signature against the trusted keyring        (400, temp removed)
//	read the manifest and check it against the filename              (400, temp removed)
//	publish the .sig, then the .clay, with link(2)                  (409, first one rolled back)
//	fsync the directory, rebuild the index, answer 200
//
// Every refusal happens before anything is published, so a refused upload leaves the packages
// directory exactly as it found it.
func (s *Server) uploadHandler(w http.ResponseWriter, r *http.Request) {
	if s.cfg.ReadOnly {
		s.fail(w, http.StatusForbidden, "server is read-only")
		return
	}

	// CLAY_REPO_MAX_UPLOAD on the whole request body, before a single byte is read. The old
	// server had ParseMultipartForm(500<<20) and no limit at the transport, so the limit was a
	// memory hint, not a limit.
	r.Body = http.MaxBytesReader(w, r.Body, s.cfg.MaxUploadBytes)

	mr, err := r.MultipartReader()
	if err != nil {
		s.fail(w, http.StatusBadRequest, "not a multipart upload: "+err.Error())
		return
	}

	var (
		pkgFilename string
		pkgTmp      string
		digest      string
		sigFilename string
		sig         []byte
	)
	// Whatever happens, the temp file goes away with the request.
	defer func() {
		if pkgTmp != "" {
			os.Remove(pkgTmp)
		}
	}()

	for {
		part, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			if isRequestTooLarge(err) {
				s.fail(w, http.StatusRequestEntityTooLarge,
					fmt.Sprintf("upload exceeds the %d byte limit", s.cfg.MaxUploadBytes))
			} else {
				s.fail(w, http.StatusBadRequest, "malformed multipart body: "+err.Error())
			}
			return
		}
		switch part.FormName() {
		case "package":
			if pkgTmp != "" {
				part.Close()
				s.fail(w, http.StatusBadRequest, "more than one 'package' part")
				return
			}
			pkgFilename, err = partFilename(part)
			if err != nil {
				part.Close()
				s.fail(w, http.StatusBadRequest, err.Error())
				return
			}
			pkgTmp, digest, err = s.receivePackage(part)
			part.Close()
			if err != nil {
				if isRequestTooLarge(err) {
					s.fail(w, http.StatusRequestEntityTooLarge,
						fmt.Sprintf("upload exceeds the %d byte limit", s.cfg.MaxUploadBytes))
				} else {
					s.fail(w, http.StatusBadRequest, err.Error())
				}
				return
			}
		case "signature":
			if sig != nil {
				part.Close()
				s.fail(w, http.StatusBadRequest, "more than one 'signature' part")
				return
			}
			sigFilename, err = partFilename(part)
			if err != nil {
				part.Close()
				s.fail(w, http.StatusBadRequest, err.Error())
				return
			}
			// A signature is 64 bytes. Read one byte past the cap so an oversized part is
			// detected rather than silently truncated into something that might verify.
			sig, err = io.ReadAll(io.LimitReader(part, maxSignatureBytes+1))
			part.Close()
			if err != nil {
				s.fail(w, http.StatusBadRequest, "cannot read the signature part: "+err.Error())
				return
			}
			if len(sig) > maxSignatureBytes {
				s.fail(w, http.StatusBadRequest,
					fmt.Sprintf("signature is larger than the %d byte limit", maxSignatureBytes))
				return
			}
		default:
			// Unknown parts are drained (bounded) rather than left unread: an unread part in a
			// multipart stream keeps the connection from being reusable.
			io.Copy(io.Discard, io.LimitReader(part, 1<<20))
			part.Close()
		}
	}

	if pkgTmp == "" {
		s.fail(w, http.StatusBadRequest, "missing 'package' file part")
		return
	}
	if sig == nil {
		s.fail(w, http.StatusBadRequest, "missing 'signature' file part: nothing is published unsigned")
		return
	}

	// --- names ----------------------------------------------------------
	pkgName, ver, arch, ok := parsePackageFilename(pkgFilename)
	if !ok {
		s.fail(w, http.StatusBadRequest,
			fmt.Sprintf("package filename %q must be <name>-<version>-<arch>.clay", pkgFilename))
		return
	}
	sigBase := strings.TrimSuffix(sigFilename, ".sig")
	// mkpkg.sh signs foo.clay -> foo.clay.sig, while the upload API also accepts the shorthand
	// foo.sig. Normalize the signature base so both naming conventions are accepted.
	if strings.HasSuffix(sigBase, ".clay") {
		sigBase = strings.TrimSuffix(sigBase, ".clay")
	}
	if sigBase+".clay" != pkgFilename {
		s.fail(w, http.StatusBadRequest,
			fmt.Sprintf("package and signature basename mismatch: %q vs %q", pkgFilename, sigFilename))
		return
	}

	// --- signature ------------------------------------------------------
	keys, err := loadTrustedKeys(s.cfg.TrustedKeysDir)
	if err != nil {
		log.Printf("WARN: trusted keyring unreadable: %v", err)
	}
	verdict, keyName := verifyDetachedSignature(keys, digest, sig)
	if verdict != sigVerified {
		log.Printf("REJECTED upload %s: %s", pkgFilename, verdict)
		s.fail(w, http.StatusBadRequest,
			fmt.Sprintf("refusing %s: %s. Nothing was written.", pkgFilename, verdict))
		return
	}

	// --- the manifest has to agree with the filename --------------------
	man, err := readPackageManifest(pkgTmp)
	if err != nil {
		s.fail(w, http.StatusBadRequest,
			fmt.Sprintf("refusing %s: cannot read its manifest: %v. Nothing was written.", pkgFilename, err))
		return
	}
	if man.Name != pkgName || man.Version != ver || man.Arch != arch {
		s.fail(w, http.StatusBadRequest, fmt.Sprintf(
			"refusing %s: its manifest says %s/%s/%s, which is not what the filename claims. "+
				"Nothing was written.", pkgFilename, man.Name, man.Version, man.Arch))
		return
	}

	// --- publish --------------------------------------------------------
	// The .sig first. A package without its signature is a package a client cannot install and
	// an operator cannot tell apart from a good one; a signature without its package is inert.
	// If the .clay then fails, the .sig published a moment ago is removed again.
	sigFinal := filepath.Join(s.cfg.PackagesDir, filepath.Base(sigFilename))
	pkgFinal := filepath.Join(s.cfg.PackagesDir, filepath.Base(pkgFilename))

	sigTmp, err := stageBytes(s.cfg.PackagesDir, sig)
	if err != nil {
		s.fail(w, http.StatusInternalServerError, "cannot stage the signature: "+err.Error())
		return
	}
	if err := publishNoClobber(sigTmp, sigFinal); err != nil {
		os.Remove(sigTmp)
		if isExist(err) {
			s.fail(w, http.StatusConflict,
				fmt.Sprintf("%s already exists in the repository", sigFilename))
			return
		}
		s.fail(w, http.StatusInternalServerError, "cannot publish the signature: "+err.Error())
		return
	}

	if err := publishNoClobber(pkgTmp, pkgFinal); err != nil {
		// Roll the signature back so a refused upload leaves nothing behind.
		os.Remove(sigFinal)
		if isExist(err) {
			s.fail(w, http.StatusConflict, fmt.Sprintf(
				"%s already exists in the repository; this server never overwrites a published "+
					"version. Nothing was written.", pkgFilename))
			return
		}
		s.fail(w, http.StatusInternalServerError, "cannot publish the package: "+err.Error())
		return
	}

	if err := syncDir(s.cfg.PackagesDir); err != nil {
		// The bytes are linked and therefore visible; only the directory entry's durability is
		// in question. Say so rather than claiming a clean success.
		log.Printf("WARN: cannot fsync %s after publishing: %v", s.cfg.PackagesDir, err)
	}

	s.rebuildIndex()

	log.Printf("Uploaded: %s (%s, signed by %s)", pkgFilename, sigFilename, keyName)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{
		"status":    "ok",
		"package":   pkgFilename,
		"signature": sigFilename,
		"sha256":    digest,
		"deps":      man.Depends,
		"signed_by": keyName,
		"message":   "Uploaded and indexed",
	})
}

// receivePackage streams the package part into a temp file in the packages directory, hashing
// it on the way. It is streamed rather than buffered because the largest package is 395 MB and
// because a temp file in the destination directory is what makes the publish atomic.
func (s *Server) receivePackage(part io.Reader) (tmpPath, digest string, err error) {
	if err := ensureDir(s.cfg.PackagesDir); err != nil {
		return "", "", fmt.Errorf("packages directory is unusable: %w", err)
	}
	// The temp file lives IN the packages directory, so the publish step is a same-filesystem
	// operation, and its name starts with '.' so the download handler cannot reach it.
	f, err := os.CreateTemp(s.cfg.PackagesDir, tempSuffix+"part")
	if err != nil {
		return "", "", fmt.Errorf("cannot create a temp file in %s: %w", s.cfg.PackagesDir, err)
	}
	tmpPath = f.Name()
	// A published repository package is world-readable (0644, the mode mkpkg.sh leaves behind);
	// the download handler refuses dotfiles, so this mode is about matching what a real
	// package looks like in the directory rather than about hiding the temp file.
	if err := f.Chmod(0644); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return "", "", err
	}

	h := sha256.New()
	// A hard ceiling on the package part: MaxBytesReader limits the whole request body, and this
	// makes the per-package limit explicit and independent of the multipart envelope around it.
	written, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(part, s.cfg.MaxUploadBytes+1))
	if err != nil {
		f.Close()
		os.Remove(tmpPath)
		if isRequestTooLarge(err) {
			return "", "", &http.MaxBytesError{Limit: s.cfg.MaxUploadBytes}
		}
		return "", "", fmt.Errorf("cannot store the package: %w", err)
	}
	if written > s.cfg.MaxUploadBytes {
		f.Close()
		os.Remove(tmpPath)
		return "", "", &http.MaxBytesError{Limit: s.cfg.MaxUploadBytes}
	}
	// fsync before the publish: rename/link orders the directory entry, not the file's
	// contents, so a crash between the two would leave a present-but-empty package.
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return "", "", fmt.Errorf("cannot fsync the uploaded package: %w", err)
	}
	if err := f.Close(); err != nil {
		os.Remove(tmpPath)
		return "", "", fmt.Errorf("cannot close the uploaded package: %w", err)
	}
	if written == 0 {
		os.Remove(tmpPath)
		return "", "", errors.New("the package part is empty")
	}
	return tmpPath, hex.EncodeToString(h.Sum(nil)), nil
}

// partFilename is the EXPLICIT path-traversal check the review asked for (H-2, "there is no
// explicit check").
//
// Go ≥1.17 applies filepath.Base to multipart.FileHeader.Filename, so a traversal string sent as
// a form filename arrives here already stripped and can only ever name something inside the
// packages directory. That is a property of the standard library, not of this server, and it is
// not asserted anywhere else, so it is asserted here: the RAW Content-Disposition parameter is
// read back and must be a plain filename. Go's own basename is then cross-checked against it.
func partFilename(part *multipart.Part) (string, error) {
	cd := part.Header.Get("Content-Disposition")
	if cd == "" {
		return "", errors.New("part has no Content-Disposition header")
	}
	_, params, err := mime.ParseMediaType(cd)
	if err != nil {
		return "", fmt.Errorf("cannot parse Content-Disposition %q: %w", cd, err)
	}
	raw, ok := params["filename"]
	if !ok || raw == "" {
		return "", errors.New("part has no filename parameter")
	}
	if raw != filepath.Base(raw) || strings.ContainsAny(raw, `/\`) || raw == "." || raw == ".." {
		return "", fmt.Errorf("filename %q is not a plain filename; path traversal is refused", raw)
	}
	if strings.HasPrefix(raw, ".") || strings.Contains(raw, tempSuffix) {
		return "", fmt.Errorf("filename %q is not a repository filename", raw)
	}
	if got := part.FileName(); got != raw {
		return "", fmt.Errorf("filename %q disagrees with the parsed header value %q", raw, got)
	}
	return raw, nil
}

// stageBytes writes a small file (the signature) to a fresh temp file in the same directory, so
// it can be published with the same atomic no-clobber link as a package. A deterministic temp
// name would collide between two concurrent uploads of the same signature.
func stageBytes(dir string, data []byte) (string, error) {
	f, err := os.CreateTemp(dir, tempSuffix+"sig")
	if err != nil {
		return "", err
	}
	tmp := f.Name()
	if _, err := f.Write(data); err != nil {
		f.Close()
		os.Remove(tmp)
		return "", err
	}
	if err := f.Chmod(0644); err != nil {
		f.Close()
		os.Remove(tmp)
		return "", err
	}
	// 64 bytes is well inside any filesystem's block, but fsync is cheap and the point of the
	// staged write is that the bytes are on the medium before the name is published.
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(tmp)
		return "", err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return "", err
	}
	return tmp, nil
}

// publishNoClobber makes `final` appear atomically, and refuses to touch it if it exists.
//
// os.Rename is the obvious choice and the wrong one: rename(2) replaces its target, so
// publishing an existing name-version would overwrite it — exactly the defect H-2 names. It
// also has no portable "fail if the target exists" flag in Go 1.22. link(2) has both
// properties: it fails with EEXIST and it is atomic. The temp file is created in the same
// directory, so the two paths are always on one filesystem and the link cannot fail with
// EXDEV.
func publishNoClobber(tmp, final string) error {
	if err := os.Link(tmp, final); err != nil {
		return err
	}
	if err := os.Remove(tmp); err != nil {
		// Both names now exist; drop the new one so the directory returns to its old state.
		os.Remove(final)
		return err
	}
	return nil
}

// isExist recognises the "the target is already there" failure of link(2), which is how an
// upload of a name-version that already exists is detected.
func isExist(err error) bool {
	return errors.Is(err, os.ErrExist) || errors.Is(err, syscall.EEXIST)
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err := d.Sync(); err != nil {
		// Some filesystems refuse fsync on a directory handle; that is not a failure of the
		// upload, so it is reported, not fatal.
		return err
	}
	return nil
}

func ensureDir(dir string) error { return os.MkdirAll(dir, 0755) }

// servePackage serves one repository file. It replaces a http.FileServer rooted at the packages
// directory, which had two problems: it served directory listings and ANY file in the
// directory, including an in-progress upload temp file, and it made no check of the name at all.
func (s *Server) servePackage(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimPrefix(r.URL.Path, "/packages/")
	if name == "" {
		s.listHandler(w, r)
		return
	}
	if err := validatePackageFilename(name); err != nil {
		s.fail(w, http.StatusBadRequest, err.Error())
		return
	}
	f, err := os.Open(filepath.Join(s.cfg.PackagesDir, name))
	if err != nil {
		s.fail(w, http.StatusNotFound, "no such package")
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		s.fail(w, http.StatusNotFound, "no such package")
		return
	}
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeContent(w, r, name, info.ModTime(), f)
}

func (s *Server) listHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(s.getIndex())
}

// healthHandler also publishes the effective limits, so a gate can compare the upload ceiling
// against the real packages/ directory instead of trusting a comment in the source.
func (s *Server) healthHandler(w http.ResponseWriter, r *http.Request) {
	nkeys, _ := countTrustedKeys(s.cfg.TrustedKeysDir)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{
		"status":           "ok",
		"packages":         len(s.getIndex()),
		"readonly":         s.cfg.ReadOnly,
		"max_upload_bytes": s.cfg.MaxUploadBytes,
		"trusted_keys":     nkeys,
		"url_style":        map[bool]string{true: "absolute", false: "base-relative"}[s.cfg.PublicURL != ""],
		"timeouts_seconds": map[string]int{
			"read_header": int(s.cfg.ReadHeaderTimeout / time.Second),
			"read":        int(s.cfg.ReadTimeout / time.Second),
			"write":       int(s.cfg.WriteTimeout / time.Second),
			"idle":        int(s.cfg.IdleTimeout / time.Second),
		},
	})
}

// newRouter is the routing table, factored out of main so the tests can drive the real one.
func newRouter(s *Server, opts ...func(*mux.Router)) *mux.Router {
	r := mux.NewRouter()
	r.HandleFunc("/health", s.healthHandler).Methods("GET")
	r.HandleFunc("/index.txt", s.writeIndexTxt).Methods("GET")
	r.HandleFunc("/packages", s.listHandler).Methods("GET")
	r.HandleFunc("/packages/{name}", s.servePackage).Methods("GET")

	protected := r.PathPrefix("/api").Subrouter()
	protected.Use(s.authMiddleware)
	protected.HandleFunc("/upload", s.uploadHandler).Methods("POST")

	for _, o := range opts {
		o(r)
	}
	return r
}

// newHTTPServer builds the http.Server with every timeout set. A bare ListenAndServe has none,
// which is what makes slowloris work against it.
func newHTTPServer(cfg Config, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              cfg.Addr,
		Handler:           h,
		ReadHeaderTimeout: cfg.ReadHeaderTimeout,
		ReadTimeout:       cfg.ReadTimeout,
		WriteTimeout:      cfg.WriteTimeout,
		IdleTimeout:       cfg.IdleTimeout,
	}
}

func main() {
	cfg := configFromEnv()
	if err := validateConfig(cfg); err != nil {
		log.Fatalf("%v", err)
	}

	if err := ensureDir(cfg.PackagesDir); err != nil {
		log.Fatalf("Failed to create packages dir: %v", err)
	}

	s := NewServer(cfg)
	router := newRouter(s)

	// Logging + CORS
	logged := handlers.CombinedLoggingHandler(os.Stdout, router)
	cors := handlers.CORS(
		handlers.AllowedOrigins([]string{"*"}),
		handlers.AllowedMethods([]string{"GET", "POST", "OPTIONS"}),
		handlers.AllowedHeaders([]string{"Authorization", "Content-Type"}),
	)(logged)

	srv := newHTTPServer(cfg, cors)

	log.Printf("Starting clay-repo-server on %s (packages: %s, readonly: %v, "+
		"upload limit: %d bytes, timeouts s: header=%d read=%d write=%d idle=%d)",
		cfg.Addr, cfg.PackagesDir, cfg.ReadOnly, cfg.MaxUploadBytes,
		cfg.ReadHeaderTimeout/time.Second, cfg.ReadTimeout/time.Second,
		cfg.WriteTimeout/time.Second, cfg.IdleTimeout/time.Second)
	if cfg.ReadOnly {
		log.Printf("READ-ONLY: this instance publishes nothing and accepts no uploads")
	}

	// Shut down cleanly so a SIGTERM between the temp file and the publish cannot leave an
	// upload half-done in the directory. The temp files are removed by the request's deferred
	// cleanup on any handler that has started, and by cleanupStaleTemps at the next startup.
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-stop
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if err := srv.Shutdown(ctx); err != nil {
			log.Printf("WARN: shutdown: %v", err)
		}
	}()

	var err error
	if cfg.TLSCert != "" && cfg.TLSKey != "" {
		err = srv.ListenAndServeTLS(cfg.TLSCert, cfg.TLSKey)
	} else {
		err = srv.ListenAndServe()
	}
	if err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("Server failed: %v", err)
	}
}

func getEnv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func envDuration(key string, def time.Duration) time.Duration {
	v := os.Getenv(key)
	if v == "" {
		return def
	}
	d, err := time.ParseDuration(v)
	if err != nil || d <= 0 {
		log.Fatalf("%s=%q is not a positive duration (e.g. 30s)", key, v)
	}
	return d
}

func envBytes(key string, def int64) int64 {
	v := os.Getenv(key)
	if v == "" {
		return def
	}
	n, err := strconv.ParseInt(v, 10, 64)
	if err != nil || n <= 0 {
		log.Fatalf("%s=%q is not a positive number of bytes", key, v)
	}
	return n
}
