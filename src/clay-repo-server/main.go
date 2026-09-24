package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/handlers"
	"github.com/gorilla/mux"
)

type Config struct {
	Addr       string
	PackagesDir string
	APIKey     string
	TLSCert    string
	TLSKey     string
	ReadOnly   bool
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

type Server struct {
	cfg     Config
	indexMu sync.RWMutex
	index   []PackageInfo
}

func NewServer(cfg Config) *Server {
	s := &Server{cfg: cfg}
	s.rebuildIndex()
	return s
}

func (s *Server) rebuildIndex() {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()

	var pkgs []PackageInfo
	entries, err := os.ReadDir(s.cfg.PackagesDir)
	if err != nil {
		log.Printf("WARN: cannot read packages dir: %v", err)
		s.index = pkgs
		return
	}

	// Map name -> latest PackageInfo (by version)
	latest := make(map[string]PackageInfo)

	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		name := e.Name()
		if !strings.HasSuffix(name, ".clay") {
			continue
		}

		// Parse name-version-arch.clay
		base := strings.TrimSuffix(name, ".clay")
		parts := strings.Split(base, "-")
		if len(parts) < 3 {
			continue
		}
		arch := parts[len(parts)-1]
		ver := parts[len(parts)-2]
		pkgName := strings.Join(parts[:len(parts)-2], "-")

		path := filepath.Join(s.cfg.PackagesDir, name)
		info, err := os.Stat(path)
		if err != nil {
			continue
		}

		// Compute SHA256
		f, err := os.Open(path)
		if err != nil {
			continue
		}
		h := sha256.New()
		io.Copy(h, f)
		f.Close()
		sum := hex.EncodeToString(h.Sum(nil))

		pkg := PackageInfo{
			Name:        pkgName,
			Version:     ver,
			Arch:        arch,
			SHA256:      sum,
			Size:        info.Size(),
			ModTime:     info.ModTime().Format(time.RFC3339),
			URL:         "/packages/" + name,
			Description: fmt.Sprintf("%s %s for %s", pkgName, ver, arch),
		}

		// Keep latest version (simple string compare for now)
		if existing, ok := latest[pkgName]; !ok || ver > existing.Version {
			latest[pkgName] = pkg
		}
	}

	for _, p := range latest {
		pkgs = append(pkgs, p)
	}
	sort.Slice(pkgs, func(i, j int) bool { return pkgs[i].Name < pkgs[j].Name })
	s.index = pkgs
	log.Printf("Index rebuilt: %d packages", len(pkgs))
}

func (s *Server) getIndex() []PackageInfo {
	s.indexMu.RLock()
	defer s.indexMu.RUnlock()
	return s.index
}

func (s *Server) writeIndexTxt(w http.ResponseWriter, r *http.Request) {
	pkgs := s.getIndex()
	w.Header().Set("Content-Type", "text/plain")
	for _, p := range pkgs {
		// name|version|arch|deps|sha256|description|url
		fmt.Fprintf(w, "%s|%s|%s|%s|%s|%s|%s\n",
			p.Name, p.Version, p.Arch, p.Deps, p.SHA256, p.Description, p.URL)
	}
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if s.cfg.APIKey == "" {
			next.ServeHTTP(w, r)
			return
		}
		auth := r.Header.Get("Authorization")
		expected := "Bearer " + s.cfg.APIKey
		if subtle.ConstantTimeCompare([]byte(auth), []byte(expected)) != 1 {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) uploadHandler(w http.ResponseWriter, r *http.Request) {
	if s.cfg.ReadOnly {
		http.Error(w, "Read-only mode", http.StatusForbidden)
		return
	}

	if err := r.ParseMultipartForm(500 << 20); err != nil { // 50MB max
		http.Error(w, "Failed to parse multipart: "+err.Error(), http.StatusBadRequest)
		return
	}

	file, header, err := r.FormFile("package")
	if err != nil {
		http.Error(w, "Missing 'package' file: "+err.Error(), http.StatusBadRequest)
		return
	}
	defer file.Close()

	sigFile, sigHeader, err := r.FormFile("signature")
	if err != nil {
		http.Error(w, "Missing 'signature' file: "+err.Error(), http.StatusBadRequest)
		return
	}
	defer sigFile.Close()

	// Validate names
	if !strings.HasSuffix(header.Filename, ".clay") {
		http.Error(w, "Package must be .clay", http.StatusBadRequest)
		return
	}
	if !strings.HasSuffix(sigHeader.Filename, ".sig") {
		http.Error(w, "Signature must be .sig", http.StatusBadRequest)
		return
	}

	basePkg := strings.TrimSuffix(header.Filename, ".clay")
	baseSig := strings.TrimSuffix(sigHeader.Filename, ".sig")
	// mkpkg.sh signs foo.clay -> foo.clay.sig, while the upload API also
	// accepts the shorthand foo.sig. Normalize the signature base so both
	// naming conventions are accepted.
	if strings.HasSuffix(baseSig, ".clay") {
		baseSig = strings.TrimSuffix(baseSig, ".clay")
	}
	if basePkg != baseSig {
		http.Error(w, "Package and signature basename mismatch", http.StatusBadRequest)
		return
	}

	// Save package
	pkgPath := filepath.Join(s.cfg.PackagesDir, header.Filename)
	dst, err := os.Create(pkgPath)
	if err != nil {
		http.Error(w, "Failed to create package file: "+err.Error(), http.StatusInternalServerError)
		return
	}
	if _, err := io.Copy(dst, file); err != nil {
		dst.Close()
		os.Remove(pkgPath)
		http.Error(w, "Failed to write package: "+err.Error(), http.StatusInternalServerError)
		return
	}
	dst.Close()

	// Save signature
	sigPath := filepath.Join(s.cfg.PackagesDir, sigHeader.Filename)
	dst, err = os.Create(sigPath)
	if err != nil {
		os.Remove(pkgPath)
		http.Error(w, "Failed to create signature file: "+err.Error(), http.StatusInternalServerError)
		return
	}
	if _, err := io.Copy(dst, sigFile); err != nil {
		dst.Close()
		os.Remove(pkgPath)
		os.Remove(sigPath)
		http.Error(w, "Failed to write signature: "+err.Error(), http.StatusInternalServerError)
		return
	}
	dst.Close()

	// Rebuild index
	s.rebuildIndex()

	log.Printf("Uploaded: %s (%s)", header.Filename, sigHeader.Filename)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{
		"status":  "ok",
		"package": header.Filename,
		"message": "Uploaded and indexed",
	})
}

func (s *Server) listHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(s.getIndex())
}

func (s *Server) healthHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func main() {
	cfg := Config{
		Addr:        getEnv("CLAY_REPO_ADDR", ":8080"),
		PackagesDir: getEnv("CLAY_REPO_PKGS", "/var/lib/clay/repo"),
		APIKey:      getEnv("CLAY_REPO_API_KEY", ""),
		TLSCert:     getEnv("CLAY_REPO_TLS_CERT", ""),
		TLSKey:      getEnv("CLAY_REPO_TLS_KEY", ""),
		ReadOnly:    getEnv("CLAY_REPO_READONLY", "false") == "true",
	}

	if err := os.MkdirAll(cfg.PackagesDir, 0755); err != nil {
		log.Fatalf("Failed to create packages dir: %v", err)
	}

	s := NewServer(cfg)

	r := mux.NewRouter()
	r.HandleFunc("/health", s.healthHandler).Methods("GET")
	r.HandleFunc("/index.txt", s.writeIndexTxt).Methods("GET")
	r.HandleFunc("/packages/", s.listHandler).Methods("GET")
	r.HandleFunc("/packages/{name}", func(w http.ResponseWriter, r *http.Request) {
		vars := mux.Vars(r)
		http.ServeFile(w, r, filepath.Join(cfg.PackagesDir, vars["name"]))
	}).Methods("GET")

	// Protected endpoints
	protected := r.PathPrefix("/api").Subrouter()
	protected.Use(s.authMiddleware)
	protected.HandleFunc("/upload", s.uploadHandler).Methods("POST")

	// Static file serving for packages (public read)
	r.PathPrefix("/packages/").Handler(http.StripPrefix("/packages/", http.FileServer(http.Dir(cfg.PackagesDir))))

	// Logging + CORS
	logged := handlers.CombinedLoggingHandler(os.Stdout, r)
	cors := handlers.CORS(
		handlers.AllowedOrigins([]string{"*"}),
		handlers.AllowedMethods([]string{"GET", "POST", "OPTIONS"}),
		handlers.AllowedHeaders([]string{"Authorization", "Content-Type"}),
	)(logged)

	log.Printf("Starting clay-repo-server on %s (packages: %s, readonly: %v)", cfg.Addr, cfg.PackagesDir, cfg.ReadOnly)

	var err error
	if cfg.TLSCert != "" && cfg.TLSKey != "" {
		err = http.ListenAndServeTLS(cfg.Addr, cfg.TLSCert, cfg.TLSKey, cors)
	} else {
		err = http.ListenAndServe(cfg.Addr, cors)
	}
	if err != nil {
		log.Fatalf("Server failed: %v", err)
	}
}

func getEnv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}