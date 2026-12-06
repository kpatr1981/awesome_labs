package update

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// release serves tag's SHA256SUMS and this platform's binary.
func release(t *testing.T, tag string, bin []byte, sum string) {
	t.Helper()
	name := AssetName(runtime.GOOS, runtime.GOARCH)
	if sum == "" {
		h := sha256.Sum256(bin)
		sum = hex.EncodeToString(h[:])
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/" + tag + "/SHA256SUMS":
			fmt.Fprintf(w, "%s  awesome_labs-other-arch\n%s  %s\n", strings.Repeat("0", 64), sum, name)
		case "/" + tag + "/" + name:
			w.Write(bin)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	old := Download
	Download = srv.URL
	t.Cleanup(func() { Download = old })
}

// fakeProbe makes the "downloaded binary" report its own contents as version.
func fakeProbe(t *testing.T) {
	old := probe
	probe = func(_ context.Context, p string) (string, error) {
		b, err := os.ReadFile(p)
		return string(b), err
	}
	t.Cleanup(func() { probe = old })
}

func target(t *testing.T) string {
	p := filepath.Join(t.TempDir(), "awesome_labs")
	if err := os.WriteFile(p, []byte("awesome_labs v0.1.0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestInstallReplacesTheBinary(t *testing.T) {
	fakeProbe(t)
	bin := []byte("awesome_labs v0.2.0\n")
	release(t, "v0.2.0", bin, "")
	p := target(t)
	if err := Install(context.Background(), "v0.2.0", p, io.Discard); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(p)
	if string(got) != string(bin) {
		t.Fatalf("target = %q", got)
	}
	if fi, _ := os.Stat(p); fi.Mode().Perm()&0o111 == 0 {
		t.Fatalf("target is not executable: %v", fi.Mode())
	}
	if left, _ := filepath.Glob(filepath.Join(filepath.Dir(p), ".awesome_labs-upgrade-*")); len(left) > 0 {
		t.Fatalf("temp files left: %v", left)
	}
}

func TestInstallKeepsTheOldBinaryOnFailure(t *testing.T) {
	cases := map[string]struct {
		tag, served, sum string
	}{
		"bad checksum":  {"v0.2.0", "awesome_labs v0.2.0\n", strings.Repeat("a", 64)},
		"wrong version": {"v0.2.0", "awesome_labs v0.1.9\n", ""},
		"missing tag":   {"v0.3.0", "", ""},
		"not a tag":     {"../../etc", "", ""},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			fakeProbe(t)
			release(t, "v0.2.0", []byte(c.served), c.sum)
			p := target(t)
			if err := Install(context.Background(), c.tag, p, io.Discard); err == nil {
				t.Fatal("Install succeeded")
			}
			if got, _ := os.ReadFile(p); string(got) != "awesome_labs v0.1.0\n" {
				t.Fatalf("old binary changed: %q", got)
			}
			if left, _ := filepath.Glob(filepath.Join(filepath.Dir(p), ".awesome_labs-upgrade-*")); len(left) > 0 {
				t.Fatalf("temp files left: %v", left)
			}
		})
	}
}

func TestChecksum(t *testing.T) {
	h := strings.Repeat("ab", 32)
	sums := []byte(h + "  awesome_labs-linux-amd64\n" + strings.Repeat("cd", 32) + " *awesome_labs-darwin-arm64\n")
	if got, err := checksum(sums, "awesome_labs-linux-amd64"); err != nil || got != h {
		t.Fatalf("linux: %q %v", got, err)
	}
	if got, err := checksum(sums, "awesome_labs-darwin-arm64"); err != nil || got != strings.Repeat("cd", 32) {
		t.Fatalf("darwin (binary-mode *): %q %v", got, err)
	}
	if _, err := checksum(sums, "awesome_labs-windows-amd64"); err == nil {
		t.Fatal("missing platform found")
	}
}
