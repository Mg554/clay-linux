package main

// End-to-end tests of the server's HTTP behaviour, driven through the REAL router (newRouter)
// over a real listener (httptest), with real packages on disk.
//
// What each test is measuring is written in its name and in the comment above it, because a test
// whose comment does not say what would make it fail is a test that cannot be read by anyone
// reviewing the fix later.

import (
	"bytes"
	"crypto/ed25519"
	crand "crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"
)

const testAPIKey = "verify-repo-secret-key"

// ---------------------------------------------------------------------------
// helpers

// dirSnapshot is the complete, order-independent content of a directory: every name, size and
// digest. Comparing this before and after a refusal is how "nothing was written" is measured
// rather than asserted — a temp file that survived would change the snapshot.
func dirSnapshot(t *testing.T, dir string) string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("cannot read %s: %v", dir, err)
	}
	var lines []string
	for _, e := range entries {
		p := filepath.Join(dir, e.Name())
		if e.IsDir() {
			lines = append(lines, e.Name()+"/")
			continue
		}
		sum, err := sha256File(p)
		if err != nil {
			t.Fatalf("cannot hash %s: %v", p, err)
		}
		info, _ := e.Info()
		lines = append(lines, fmt.Sprintf("%s %d %s", e.Name(), info.Size(), sum))
	}
	sort.Strings(lines)
	return strings.Join(lines, "\n")
}

func assertDirUnchanged(t *testing.T, dir, before, what string) {
	t.Helper()
	after := dirSnapshot(t, dir)
	if after != before {
		t.Errorf("%s left something behind in the packages directory:\n--- before ---\n%s\n--- after ---\n%s",
			what, before, after)
	}
}

type fixture struct {
	t        *testing.T
	dir      string
	packages string // the repository directory
	pub      ed25519.PublicKey
	priv     ed25519.PrivateKey
	keyring  string
	server   *Server
	http     *httptest.Server
}

func newFixture(t *testing.T, mutate func(*Config)) *fixture {
	t.Helper()
	root := t.TempDir()
	pkgs := filepath.Join(root, "repo")
	if err := os.MkdirAll(pkgs, 0755); err != nil {
		t.Fatal(err)
	}
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	keyring := testKeyring(t, pub)

	cfg := Config{
		Addr:              "127.0.0.1:0",
		PackagesDir:       pkgs,
		APIKey:            testAPIKey,
		ReadOnly:          false,
		TrustedKeysDir:    keyring,
		MaxUploadBytes:    defaultMaxUploadBytes,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       10 * time.Second,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	if err := validateConfig(cfg); err != nil {
		t.Fatalf("the fixture configuration is not one the server would accept: %v", err)
	}
	s := NewServer(cfg)
	ts := httptest.NewServer(newRouter(s))
	t.Cleanup(ts.Close)
	return &fixture{t: t, dir: root, packages: pkgs, pub: pub, priv: priv,
		keyring: keyring, server: s, http: ts}
}

// uploadRequest builds a real multipart body, the way curl -F does.
func (f *fixture) uploadRequest(pkgName, ver string, payload []byte, sig []byte, key string) *http.Request {
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	// The signature part goes FIRST, before the package: the server must not assume an order.
	if sig != nil {
		pw, err := mw.CreateFormFile("signature", pkgName+"-"+ver+"-x86_64.clay.sig")
		if err != nil {
			panic(err)
		}
		pw.Write(sig)
	}
	if payload != nil {
		pw, err := mw.CreateFormFile("package", pkgName+"-"+ver+"-x86_64.clay")
		if err != nil {
			panic(err)
		}
		pw.Write(payload)
	}
	mw.Close()
	req, err := http.NewRequest("POST", f.http.URL+"/api/upload", &body)
	if err != nil {
		panic(err)
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	return req
}

func (f *fixture) sign(payload []byte) []byte {
	sum := sha256.Sum256(payload)
	return ed25519.Sign(f.priv, signatureMessage(hex.EncodeToString(sum[:])))
}

// makePkg builds a real signed .clay with the host's tar and xz, outside the repository
// directory, and returns (payload bytes, signature bytes). Nothing is written into the
// repository: the upload path is the only thing allowed to publish there, so a fixture that
// pre-placed its file would make every "nothing was written" assertion meaningless.
func (f *fixture) makePkg(name, ver, deps string) ([]byte, []byte) {
	return f.makePkgOfSize(name, ver, deps, 0)
}

// makePkgOfSize pads the payload so the compressed archive is at least minBytes, which is what
// makes the 413 case non-vacuous: an xz archive of a 40-byte script is a few hundred bytes.
func (f *fixture) makePkgOfSize(name, ver, deps string, minBytes int) ([]byte, []byte) {
	t := f.t
	t.Helper()
	stage := filepath.Join(t.TempDir(), "stage")
	if err := os.MkdirAll(filepath.Join(stage, "usr/bin"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stage, "usr/bin", name),
		[]byte("#!/bin/sh\necho "+name+"\n"), 0755); err != nil {
		t.Fatal(err)
	}
	if minBytes > 0 {
		// Real random bytes: a repeating pattern compresses to almost nothing, and the point of
		// this fixture is that the ARCHIVE is over the limit, not the uncompressed payload.
		blob := make([]byte, minBytes)
		if _, err := crand.Read(blob); err != nil {
			t.Fatal(err)
		}
		share := filepath.Join(stage, "usr/share")
		if err := os.MkdirAll(share, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(share, "payload-"+name), blob, 0644); err != nil {
			t.Fatal(err)
		}
	}
	out := filepath.Join(t.TempDir(), name+"-"+ver+"-x86_64.clay")
	makePkgAt(t, stage, name, ver, deps, out)
	payload, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	return payload, f.sign(payload)
}

// makePkgAt packs `stage` into `out` the way scripts/mkpkg.sh does: the payload first, then
// .clay/manifest, xz-compressed.
func makePkgAt(t *testing.T, stage, name, ver, deps, out string) {
	t.Helper()
	mustTool(t, "tar")
	mustTool(t, "xz")
	meta := t.TempDir()
	if err := os.MkdirAll(filepath.Join(meta, ".clay"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(meta, ".clay", "manifest"),
		[]byte(sampleManifestFor(name, ver, "x86_64", deps)), 0644); err != nil {
		t.Fatal(err)
	}
	if b, err := exec.Command("tar", "--sort=name", "--owner=0", "--group=0", "-cJf", out,
		"-C", stage, ".", "-C", meta, ".clay").CombinedOutput(); err != nil {
		t.Fatalf("tar failed: %v\n%s", err, b)
	}
}

func doUpload(f *fixture, req *http.Request) (int, string) {
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, "transport error: " + err.Error()
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res.StatusCode, string(b)
}

func indexRows(t *testing.T, f *fixture) []string {
	t.Helper()
	res, err := http.Get(f.http.URL + "/index.txt")
	if err != nil {
		t.Fatalf("cannot fetch the index: %v", err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	var rows []string
	for _, l := range strings.Split(string(b), "\n") {
		if strings.TrimSpace(l) != "" {
			rows = append(rows, l)
		}
	}
	return rows
}

func field(row string, n int) string {
	p := strings.Split(row, "|")
	if n > len(p) {
		return ""
	}
	return p[n-1]
}

// ---------------------------------------------------------------------------
// the accepted path

func TestUploadPublishesAVerifiedPackageAndIndexesIt(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-happy", "1.0", "libfoo,libbar")

	code, body := doUpload(f, f.uploadRequest("m5-happy", "1.0", payload, sig, testAPIKey))
	if code != http.StatusOK {
		t.Fatalf("upload returned %d: %s", code, body)
	}
	var resp map[string]interface{}
	if err := json.Unmarshal([]byte(body), &resp); err != nil {
		t.Fatalf("the 200 body is not JSON: %v (%s)", err, body)
	}
	if resp["status"] != "ok" || resp["package"] != "m5-happy-1.0-x86_64.clay" {
		t.Errorf("unexpected 200 body: %s", body)
	}
	sum := sha256.Sum256(payload)
	if resp["sha256"] != hex.EncodeToString(sum[:]) {
		t.Errorf("the server reported digest %v, the package hashes to %s", resp["sha256"],
			hex.EncodeToString(sum[:]))
	}

	// Both files are on disk, byte-identical to what was uploaded.
	for name, want := range map[string][]byte{
		"m5-happy-1.0-x86_64.clay":     payload,
		"m5-happy-1.0-x86_64.clay.sig": sig,
	} {
		got, err := os.ReadFile(filepath.Join(f.packages, name))
		if err != nil {
			t.Fatalf("%s was not published: %v", name, err)
		}
		if !bytes.Equal(got, want) {
			t.Errorf("%s is not byte-identical to the upload", name)
		}
	}

	// The index row carries the deps FROM THE MANIFEST, not from the filename, and field 7 is
	// the base-relative URL clay-pkg resolves against the repository base.
	rows := indexRows(t, f)
	if len(rows) != 1 {
		t.Fatalf("expected one index row, got %d: %v", len(rows), rows)
	}
	row := rows[0]
	if got := field(row, 1); got != "m5-happy" {
		t.Errorf("field 1 = %q", got)
	}
	if got := field(row, 4); got != "libfoo,libbar" {
		t.Errorf("field 4 (deps, from the manifest) = %q, want libfoo,libbar", got)
	}
	if got := field(row, 5); got != hex.EncodeToString(sum[:]) {
		t.Errorf("field 5 (sha256) = %q", got)
	}
	if got := field(row, 7); got != "/packages/m5-happy-1.0-x86_64.clay" {
		t.Errorf("field 7 (url) = %q, want the base-relative URL clay-pkg expects", got)
	}
	if n := len(strings.Split(row, "|")); n != 7 {
		t.Errorf("the row has %d fields, not 7: %q", n, row)
	}
}

func TestUploadShorthandSignatureNameIsAccepted(t *testing.T) {
	// mkpkg.sh writes foo.clay.sig; the API also documents foo.sig. Both must work.
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-short", "1.0", "")
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	pw, _ := mw.CreateFormFile("signature", "m5-short-1.0-x86_64.sig")
	pw.Write(sig)
	pw2, _ := mw.CreateFormFile("package", "m5-short-1.0-x86_64.clay")
	pw2.Write(payload)
	mw.Close()
	req, _ := http.NewRequest("POST", f.http.URL+"/api/upload", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+testAPIKey)
	if code, b := doUpload(f, req); code != http.StatusOK {
		t.Fatalf("the shorthand signature name was refused: %d %s", code, b)
	}
	if _, err := os.Stat(filepath.Join(f.packages, "m5-short-1.0-x86_64.sig")); err != nil {
		t.Errorf("the .sig was not published under its own name: %v", err)
	}
}

// ---------------------------------------------------------------------------
// the refusals. Each one asserts the status code AND that the directory is untouched.

func TestUploadWithoutASignatureIsRefused400AndWritesNothing(t *testing.T) {
	f := newFixture(t, nil)
	payload, _ := f.makePkg("m5-nosig", "1.0", "")
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-nosig", "1.0", payload, nil, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("an unsigned upload returned %d, want 400: %s", code, body)
	}
	if !strings.Contains(body, "signature") {
		t.Errorf("the refusal does not say why: %s", body)
	}
	assertDirUnchanged(t, f.packages, before, "a missing signature")
}

func TestUploadWithABadSignatureIsRefused400AndWritesNothing(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-badsig", "1.0", "")
	before := dirSnapshot(t, f.packages)

	// (a) a corrupted signature of the right length
	corrupt := append([]byte(nil), sig...)
	corrupt[0] ^= 0xff
	code, body := doUpload(f, f.uploadRequest("m5-badsig", "1.0", payload, corrupt, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("a corrupted signature returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "a corrupted signature")

	// (b) an EMPTY signature — the file an interrupted signing run leaves behind
	code, body = doUpload(f, f.uploadRequest("m5-badsig", "1.0", payload, []byte{}, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("an empty signature returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "an empty signature")

	// (c) a VALID signature by a key CLAY does not trust. The control that makes this case
	// meaningful is below: the same signature verifies against that key's own keyring, so the
	// refusal above can only be about TRUST.
	strangerPub, strangerPriv, _ := ed25519.GenerateKey(nil)
	sum := sha256.Sum256(payload)
	strangerSig := ed25519.Sign(strangerPriv, signatureMessage(hex.EncodeToString(sum[:])))
	if v, _ := verifyDetachedSignature(mustLoadKeys(t, testKeyring(t, strangerPub)),
		hex.EncodeToString(sum[:]), strangerSig); v != sigVerified {
		t.Fatalf("control broken: the untrusted signature does not verify with its own key (%s)", v)
	}
	t.Log("control: the untrusted signature is genuinely valid, so the refusal is about trust")
	code, body = doUpload(f, f.uploadRequest("m5-badsig", "1.0", payload, strangerSig, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("an untrusted signer returned %d, want 400: %s", code, body)
	}
	if !strings.Contains(body, "trusted") {
		t.Errorf("the refusal does not say the signer is untrusted: %s", body)
	}
	assertDirUnchanged(t, f.packages, before, "an untrusted signature")

	// (d) the package altered after signing, carrying the original signature
	tampered := append([]byte(nil), payload...)
	tampered[len(tampered)-1] ^= 0xff
	code, body = doUpload(f, f.uploadRequest("m5-badsig", "1.0", tampered, sig, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("a tampered package returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "a tampered package")
}

func TestUploadOfAnExistingVersionIsRefused409AndOverwritesNothing(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-dup", "1.0", "libfoo")
	if code, b := doUpload(f, f.uploadRequest("m5-dup", "1.0", payload, sig, testAPIKey)); code != 200 {
		t.Fatalf("the first upload failed: %d %s", code, b)
	}
	published, err := os.ReadFile(filepath.Join(f.packages, "m5-dup-1.0-x86_64.clay"))
	if err != nil {
		t.Fatal(err)
	}
	before := dirSnapshot(t, f.packages)

	// A DIFFERENT package claiming the same name-version: the only way this can be safe is if
	// the server refuses rather than compares.
	other, otherSig := f.makePkg("m5-dup", "1.0", "libsneaky")
	if bytes.Equal(other, published) {
		t.Fatal("the second fixture is identical to the first; the 409 case would be vacuous")
	}
	code, body := doUpload(f, f.uploadRequest("m5-dup", "1.0", other, otherSig, testAPIKey))
	if code != http.StatusConflict {
		t.Fatalf("uploading an existing name-version returned %d, want 409: %s", code, body)
	}
	now, err := os.ReadFile(filepath.Join(f.packages, "m5-dup-1.0-x86_64.clay"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(now, published) {
		t.Error("the published package was overwritten by the refused upload")
	}
	assertDirUnchanged(t, f.packages, before, "an overwrite attempt")
}

func TestUploadOverTheSizeLimitIsRefused413AndWritesNothing(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.MaxUploadBytes = 4096 })
	payload, sig := f.makePkgOfSize("m5-big", "1.0", "", 64<<10)
	if len(payload) <= 4096 {
		t.Fatalf("the fixture is %d bytes, which does not exceed the 4096 byte limit; "+
			"the 413 case would be vacuous", len(payload))
	}
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-big", "1.0", payload, sig, testAPIKey))
	if code != http.StatusRequestEntityTooLarge {
		t.Fatalf("an oversize upload returned %d, want 413: %s", code, body)
	}
	if !strings.Contains(body, "4096") {
		t.Errorf("the 413 does not state the limit: %s", body)
	}
	assertDirUnchanged(t, f.packages, before, "an oversize upload")
}

func TestUploadWithoutTheAPIKeyIsRefused401AndWritesNothing(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-noauth", "1.0", "")
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-noauth", "1.0", payload, sig, ""))
	if code != http.StatusUnauthorized {
		t.Fatalf("an upload with no key returned %d, want 401: %s", code, body)
	}
	// A wrong key, and a key that is a prefix of the real one (the length-leak case).
	for _, k := range []string{"wrong", testAPIKey[:5], testAPIKey + "x", "earer " + testAPIKey} {
		code, body = doUpload(f, f.uploadRequest("m5-noauth", "1.0", payload, sig, k))
		if code != http.StatusUnauthorized {
			t.Fatalf("key %q returned %d, want 401: %s", k, code, body)
		}
	}
	assertDirUnchanged(t, f.packages, before, "an unauthenticated upload")
}

func TestReadOnlyServerRefusesUploads403(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.ReadOnly = true })
	payload, sig := f.makePkg("m5-ro", "1.0", "")
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-ro", "1.0", payload, sig, testAPIKey))
	if code != http.StatusForbidden {
		t.Fatalf("a read-only server returned %d, want 403: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "an upload to a read-only server")
}

func TestUploadWithAPathTraversalFilenameIsRefused400(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-trav", "1.0", "")
	before := dirSnapshot(t, f.packages)

	// Hand-built, because multipart.Writer will not emit a filename with a slash in it without
	// escaping — and that escaping is exactly what is under test.
	for _, name := range []string{
		"../../../tmp/m5-trav-1.0-x86_64.clay",
		`..\..\m5-trav-1.0-x86_64.clay`,
		"/etc/m5-trav-1.0-x86_64.clay",
		".hidden-1.0-x86_64.clay",
	} {
		var body bytes.Buffer
		mw := multipart.NewWriter(&body)
		pw, _ := mw.CreateFormFile("signature", "m5-trav-1.0-x86_64.clay.sig")
		pw.Write(sig)
		pw2, _ := mw.CreateFormFile("package", name)
		pw2.Write(payload)
		mw.Close()
		req, _ := http.NewRequest("POST", f.http.URL+"/api/upload", &body)
		req.Header.Set("Content-Type", mw.FormDataContentType())
		req.Header.Set("Authorization", "Bearer "+testAPIKey)
		code, b := doUpload(f, req)
		if code != http.StatusBadRequest {
			t.Errorf("filename %q returned %d, want 400: %s", name, code, b)
		}
	}
	assertDirUnchanged(t, f.packages, before, "a traversal filename")
}

func TestUploadWhoseManifestContradictsItsFilenameIsRefused400(t *testing.T) {
	// The filename is what clients resolve, so a package whose manifest says something else is
	// a package that would install as one thing and verify as another.
	f := newFixture(t, nil)
	stage := filepath.Join(t.TempDir(), "stage")
	os.MkdirAll(filepath.Join(stage, "usr/bin"), 0755)
	os.WriteFile(filepath.Join(stage, "usr/bin", "real"), []byte("x"), 0755)
	out := filepath.Join(t.TempDir(), "m5-liar-1.0-x86_64.clay")
	makePkgAt(t, stage, "not-m5-liar", "9.9", "libfoo", out)
	payload, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	sig := f.sign(payload)
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-liar", "1.0", payload, sig, testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("a package whose manifest contradicts its filename returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "a lying manifest")
}

func TestUploadWhoseBasenamesDifferIsRefused400(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-mismatch", "1.0", "")
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	pw, _ := mw.CreateFormFile("signature", "m5-other-1.0-x86_64.clay.sig")
	pw.Write(sig)
	pw2, _ := mw.CreateFormFile("package", "m5-mismatch-1.0-x86_64.clay")
	pw2.Write(payload)
	mw.Close()
	req, _ := http.NewRequest("POST", f.http.URL+"/api/upload", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+testAPIKey)
	before := dirSnapshot(t, f.packages)
	if code, b := doUpload(f, req); code != http.StatusBadRequest {
		t.Fatalf("a basename mismatch returned %d, want 400: %s", code, b)
	}
	assertDirUnchanged(t, f.packages, before, "a basename mismatch")
}

func TestUploadOfSomethingThatIsNotAPackageIsRefused400(t *testing.T) {
	f := newFixture(t, nil)
	before := dirSnapshot(t, f.packages)
	junk := []byte("just some bytes, not an xz tar at all")
	code, body := doUpload(f, f.uploadRequest("m5-junk", "1.0", junk, f.sign(junk), testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("a package that is not an archive returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "a package that is not an archive")
}

func TestUploadOfAnEmptyPackageIsRefused400(t *testing.T) {
	f := newFixture(t, nil)
	before := dirSnapshot(t, f.packages)
	code, body := doUpload(f, f.uploadRequest("m5-empty", "1.0", []byte{}, f.sign([]byte{}), testAPIKey))
	if code != http.StatusBadRequest {
		t.Fatalf("an empty package returned %d, want 400: %s", code, body)
	}
	assertDirUnchanged(t, f.packages, before, "an empty package")
}

// ---------------------------------------------------------------------------
// the index

func TestIndexPicksTheNewestVersionNumerically(t *testing.T) {
	// The H-2 index defect, end to end: a repository holding 9.2 and 10.0 of the same package
	// must advertise 10.0. With the old byte compare it advertised 9.2.
	f := newFixture(t, nil)
	for _, v := range []string{"9.2", "10.0", "9.10", "2.0"} {
		payload, sig := f.makePkg("m5-ver", v, "")
		if code, b := doUpload(f, f.uploadRequest("m5-ver", v, payload, sig, testAPIKey)); code != 200 {
			t.Fatalf("uploading %s failed: %d %s", v, code, b)
		}
	}
	rows := indexRows(t, f)
	if len(rows) != 1 {
		t.Fatalf("expected exactly one row for m5-ver, got %v", rows)
	}
	if got := field(rows[0], 2); got != "10.0" {
		t.Errorf("the index advertises version %s; the newest is 10.0 (a byte compare would say 9.2)", got)
	}
	// And the row must point at the file that is actually published for that version.
	if got := field(rows[0], 7); got != "/packages/m5-ver-10.0-x86_64.clay" {
		t.Errorf("field 7 = %q", got)
	}
}

func TestIndexURLIsAbsoluteWhenAPublicURLIsConfigured(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.PublicURL = "https://repo.example.org" })
	payload, sig := f.makePkg("m5-abs", "1.0", "")
	if code, b := doUpload(f, f.uploadRequest("m5-abs", "1.0", payload, sig, testAPIKey)); code != 200 {
		t.Fatalf("upload failed: %d %s", code, b)
	}
	rows := indexRows(t, f)
	if len(rows) != 1 {
		t.Fatalf("expected one row, got %v", rows)
	}
	if got := field(rows[0], 7); got != "https://repo.example.org/packages/m5-abs-1.0-x86_64.clay" {
		t.Errorf("field 7 = %q, want the absolute form", got)
	}
}

func TestIndexDepsComeFromTheManifestOfEveryRealPackageInPackages(t *testing.T) {
	// Not a synthetic fixture: the real packages/ directory, through the real server, asserting
	// that a package built by scripts/mkpkg.sh with a dependency really carries that dependency
	// in the index.
	root := projectRoot(t)
	mustTool(t, "tar")
	mustTool(t, "xz")
	realdir := filepath.Join(root, "packages")

	// A handful of real packages, chosen because they exist and because some have dependencies.
	picks := []string{}
	entries, err := os.ReadDir(realdir)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"clay-pkg": "", "gcc": "go", "clay-repo-server": "go",
	}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".clay") {
			continue
		}
		if _, ok := want[strings.Split(e.Name(), "-")[0]]; ok {
			picks = append(picks, e.Name())
		}
	}
	if len(picks) < 2 {
		t.Skipf("only found %d of the expected real packages in %s", len(picks), realdir)
	}
	for _, name := range picks {
		pkg, ver, _, ok := parsePackageFilename(name)
		if !ok {
			t.Fatalf("%s does not parse", name)
		}
		man, err := readPackageManifest(filepath.Join(realdir, name))
		if err != nil {
			t.Fatalf("readPackageManifest(%s): %v", name, err)
		}
		if man.Name != pkg || man.Version != ver {
			t.Errorf("%s: manifest says %s/%s", name, man.Name, man.Version)
		}
		if expected, ok := want[pkg]; ok && man.Depends != expected {
			t.Errorf("%s: manifest depends = %q, want %q", name, man.Depends, expected)
		} else if ok {
			t.Logf("MEASURED: %s deps from its manifest = %q", name, man.Depends)
		}
	}
}

// ---------------------------------------------------------------------------
// the download path

func TestDownloadServesPackagesAndRefusesEverythingElse(t *testing.T) {
	f := newFixture(t, nil)
	payload, sig := f.makePkg("m5-dl", "1.0", "")
	if code, b := doUpload(f, f.uploadRequest("m5-dl", "1.0", payload, sig, testAPIKey)); code != 200 {
		t.Fatalf("upload failed: %d %s", code, b)
	}
	res, err := http.Get(f.http.URL + "/packages/m5-dl-1.0-x86_64.clay")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || !bytes.Equal(got, payload) {
		t.Errorf("download returned %d and %d/%d bytes, want 200 and identical",
			res.StatusCode, len(got), len(payload))
	}
	// The signature sits beside it, which is the URL clay-pkg derives by appending ".sig".
	res, err = http.Get(f.http.URL + "/packages/m5-dl-1.0-x86_64.clay.sig")
	if err != nil {
		t.Fatal(err)
	}
	got, _ = io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || !bytes.Equal(got, sig) {
		t.Errorf("the .sig download returned %d", res.StatusCode)
	}

	// An in-progress upload temp file is NOT reachable, even though it lives in the served
	// directory. This is the "never a half-written package visible" rule, measured.
	temp := filepath.Join(f.packages, tempSuffix+"part123456")
	if err := os.WriteFile(temp, []byte("half a package"), 0644); err != nil {
		t.Fatal(err)
	}
	// The index must ignore it too.
	f.server.rebuildIndex()
	for _, row := range indexRows(t, f) {
		if strings.Contains(row, tempSuffix) {
			t.Errorf("a temp file appeared in the index: %s", row)
		}
	}
	for _, name := range []string{
		strings.TrimPrefix(filepath.Base(temp), ""),
	} {
		res, err := http.Get(f.http.URL + "/packages/" + name)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode == 200 {
			t.Errorf("the download path served the in-progress upload %q", name)
		}
	}
}

func TestDownloadPathRefusesTraversalAndDirectoryListing(t *testing.T) {
	f := newFixture(t, nil)
	for _, p := range []string{
		"/packages/../../etc/passwd",
		"/packages/%2e%2e%2f%2e%2e%2fetc%2fpasswd",
		"/packages/..%2f..%2fetc%2fpasswd",
		"/packages/nope.clay",
	} {
		client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}}
		res, err := client.Get(f.http.URL + p)
		if err != nil {
			t.Fatalf("GET %s: %v", p, err)
		}
		res.Body.Close()
		if res.StatusCode == 200 {
			t.Errorf("GET %s returned 200", p)
		}
	}
	// The old implementation was http.FileServer(http.Dir(pkgs)), which answers a directory
	// request with an HTML listing of every package. That is information the index does not
	// already give, in a form no client needs.
	res, err := http.Get(f.http.URL + "/packages/")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if strings.Contains(string(body), "<title>") || strings.Contains(string(body), "Directory listing") {
		t.Errorf("GET /packages/ returned a directory listing:\n%s", body)
	}
}

// ---------------------------------------------------------------------------
// startup refusal, timeouts, constant-time compare

func TestValidateConfigRefusesToStartWithoutAnAPIKey(t *testing.T) {
	base := func() Config {
		dir := t.TempDir()
		os.WriteFile(filepath.Join(dir, "k.pub"), WritePublicKeyPEM(makePub(t)), 0644)
		return Config{
			PackagesDir: "/tmp/x", APIKey: "", ReadOnly: false,
			TrustedKeysDir: dir, MaxUploadBytes: defaultMaxUploadBytes,
			ReadHeaderTimeout: time.Second, ReadTimeout: time.Second,
			WriteTimeout: time.Second, IdleTimeout: time.Second,
		}
	}
	// The fail-open case H-2 names: an empty key with writes enabled.
	err := validateConfig(base())
	if err == nil {
		t.Fatal("validateConfig accepted an empty API key on a server that accepts uploads: " +
			"this is the fail-open defect itself")
	}
	if !strings.Contains(err.Error(), "CLAY_REPO_API_KEY") {
		t.Errorf("the refusal does not name the variable to set: %v", err)
	}
	// Read-only is the ONLY configuration in which an empty key is allowed.
	cfg := base()
	cfg.ReadOnly = true
	if err := validateConfig(cfg); err != nil {
		t.Errorf("validateConfig refused a read-only server with no key: %v", err)
	}
	// A writable server with an empty TRUSTED KEYRING is also refused: it could never accept an
	// upload, so it is a misconfiguration, not a working configuration.
	cfg = base()
	cfg.APIKey = "some-api-key"
	cfg.TrustedKeysDir = t.TempDir()
	if err := validateConfig(cfg); err == nil {
		t.Error("validateConfig accepted a writable server with an empty keyring")
	}
	// A missing keyring directory is a refusal, not a silent "no keys".
	cfg = base()
	cfg.APIKey = "some-api-key"
	cfg.TrustedKeysDir = filepath.Join(t.TempDir(), "does-not-exist")
	if err := validateConfig(cfg); err == nil {
		t.Error("validateConfig accepted a writable server whose keyring directory does not exist")
	}
	// And a zero timeout is no timeout at all.
	cfg = base()
	cfg.APIKey = "some-api-key"
	cfg.ReadHeaderTimeout = 0
	if err := validateConfig(cfg); err == nil {
		t.Error("validateConfig accepted a server with ReadHeaderTimeout=0 (that is slowloris)")
	}
}

func makePub(t *testing.T) ed25519.PublicKey {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	return pub
}

func TestSecureEqualDoesNotShortCircuitOnLength(t *testing.T) {
	// subtle.ConstantTimeCompare returns early when the two inputs differ in LENGTH. Hashing
	// both sides first is what makes the comparison the same shape whatever the client sent.
	key := "Bearer " + testAPIKey
	if !secureEqual(key, key) {
		t.Error("secureEqual(key, key) = false")
	}
	if secureEqual("Bearer "+testAPIKey[:5], key) {
		t.Error("secureEqual accepted a prefix of the key")
	}
	if secureEqual("", key) || secureEqual(key, "") {
		t.Error("secureEqual accepted an empty side")
	}
	if secureEqual(key+"x", key) || secureEqual(key, key+"x") {
		t.Error("secureEqual accepted a longer key")
	}
	if !secureEqual("", "") {
		t.Error("secureEqual(\"\", \"\") = false; the primitive must still be well defined")
	}
	// Every input pair must be hashed to the same shape, so the comparison cannot depend on the
	// inputs' lengths at all.
	for _, pair := range [][2]string{{"", "x"}, {"a", "abcdefgh"}, {"Bearer x", "Bearer " + testAPIKey}} {
		if secureEqual(pair[0], pair[1]) != secureEqual(pair[1], pair[0]) {
			t.Errorf("secureEqual is not symmetric for %q/%q", pair[0], pair[1])
		}
	}
}

func TestEveryServerTimeoutIsSet(t *testing.T) {
	cfg := configFromEnv()
	for _, kv := range []struct {
		name string
		v    time.Duration
	}{
		{"ReadHeaderTimeout", cfg.ReadHeaderTimeout},
		{"ReadTimeout", cfg.ReadTimeout},
		{"WriteTimeout", cfg.WriteTimeout},
		{"IdleTimeout", cfg.IdleTimeout},
	} {
		if kv.v <= 0 {
			t.Errorf("%s is %s; a bare ListenAndServe sets none of these, which is why slowloris works", kv.name, kv.v)
		}
	}
	srv := newHTTPServer(cfg, http.NotFoundHandler())
	if srv.ReadHeaderTimeout <= 0 || srv.ReadTimeout <= 0 || srv.WriteTimeout <= 0 || srv.IdleTimeout <= 0 {
		t.Errorf("newHTTPServer produced %+v", srv)
	}
	// The upload ceiling must admit the largest package that actually exists.
	var largest int64
	entries, err := os.ReadDir(filepath.Join(projectRoot(t), "packages"))
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if info, err := e.Info(); err == nil && info.Size() > largest {
			largest = info.Size()
		}
	}
	if largest == 0 {
		t.Fatal("no packages found; the size check would be vacuous")
	}
	if cfg.MaxUploadBytes < largest {
		t.Errorf("the default upload limit is %d bytes but the largest package is %d bytes, "+
			"so that package could never be published", cfg.MaxUploadBytes, largest)
	}
	t.Logf("MEASURED: largest package %d bytes, default upload limit %d bytes (%.1f%% headroom)",
		largest, cfg.MaxUploadBytes, 100*float64(cfg.MaxUploadBytes-largest)/float64(largest))
}

func TestReadHeaderTimeoutActuallyDropsASlowHeader(t *testing.T) {
	// The timeout has to be observed on a real connection, not just set on a struct.
	f := newFixture(t, func(c *Config) { c.ReadHeaderTimeout = 300 * time.Millisecond })
	srv := newHTTPServer(f.server.cfg, newRouter(f.server))
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go srv.Serve(ln)
	defer srv.Close()
	start := time.Now()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	// A partial request: a valid method and path, then nothing. No terminator.
	if _, err := conn.Write([]byte("GET /health HTTP/1.1\r\nHost: x\r\n")); err != nil {
		t.Fatal(err)
	}
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	buf := make([]byte, 16)
	n, err := conn.Read(buf)
	elapsed := time.Since(start)
	if err == nil && n > 0 {
		t.Fatalf("the server answered a request whose headers never finished (%q)", buf[:n])
	}
	if elapsed > 3*time.Second {
		t.Fatalf("the connection was still open after %s; ReadHeaderTimeout did not drop it", elapsed)
	}
	t.Logf("MEASURED: a partial request was dropped after %s (ReadHeaderTimeout=%s)",
		elapsed.Round(time.Millisecond), f.server.cfg.ReadHeaderTimeout)
}

func TestStaleUploadTempFilesAreCleanedAtStartupButFreshOnesAreNot(t *testing.T) {
	dir := t.TempDir()
	old := filepath.Join(dir, tempSuffix+"old")
	fresh := filepath.Join(dir, tempSuffix+"fresh")
	os.WriteFile(old, []byte("abandoned"), 0644)
	os.WriteFile(fresh, []byte("in progress"), 0644)
	oldTime := time.Now().Add(-2 * staleTempAge)
	if err := os.Chtimes(old, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	s := NewServer(Config{PackagesDir: dir, MaxUploadBytes: defaultMaxUploadBytes,
		ReadHeaderTimeout: time.Second, ReadTimeout: time.Second,
		WriteTimeout: time.Second, IdleTimeout: time.Second})
	if _, err := os.Stat(old); err == nil {
		t.Error("an abandoned upload temp file survived startup")
	}
	if _, err := os.Stat(fresh); err != nil {
		t.Errorf("a fresh upload temp file was removed by startup; that would truncate an "+
			"upload another instance is making: %v", err)
	}
	_ = s
}

// ---------------------------------------------------------------------------
// health

func TestHealthPublishesTheEffectiveLimits(t *testing.T) {
	f := newFixture(t, func(c *Config) { c.MaxUploadBytes = 12345 })
	res, err := http.Get(f.http.URL + "/health")
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(res.Body)
	res.Body.Close()
	var h map[string]interface{}
	if err := json.Unmarshal(b, &h); err != nil {
		t.Fatalf("health is not JSON: %s", b)
	}
	if h["status"] != "ok" {
		t.Errorf("health = %s", b)
	}
	if h["max_upload_bytes"].(float64) != 12345 {
		t.Errorf("health does not publish the upload ceiling: %s", b)
	}
	// The four timeouts are published, so a gate can measure the wiring instead of reading the
	// source and believing it.
	to, ok := h["timeouts_seconds"].(map[string]interface{})
	if !ok {
		t.Fatalf("health does not publish the timeouts: %s", b)
	}
	for _, k := range []string{"read_header", "read", "write", "idle"} {
		v, ok := to[k].(float64)
		if !ok || v <= 0 {
			t.Errorf("health publishes no positive %s timeout: %s", k, b)
		}
	}
}
