package update

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

// Download is where release assets are fetched from (tests point it elsewhere).
var Download = "https://github.com/" + Repo + "/releases/download"

// maxBinary caps a download: a release binary is ~20 MB.
const maxBinary = 256 << 20

// tagRE is the shape of a release tag.
var tagRE = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+$`)

// ValidTag reports whether tag looks like a release tag ("v1.2.3").
func ValidTag(tag string) bool { return tagRE.MatchString(tag) }

// AssetName is the release file for an OS and architecture, as make release names it.
func AssetName(goos, goarch string) string { return "awesome_labs-" + goos + "-" + goarch }

// probe runs a downloaded binary's "version" (tests replace it).
var probe = func(ctx context.Context, path string) (string, error) {
	out, err := exec.CommandContext(ctx, path, "version").Output()
	return string(out), err
}

// Executable is the file of the running awesome_labs, with symlinks resolved.
func Executable() (string, error) {
	p, err := os.Executable()
	if err != nil {
		return "", err
	}
	return filepath.EvalSymlinks(p)
}

// Install replaces the binary at target with release tag for this OS and
// architecture. The download is checked against the release's SHA256SUMS and
// must run and report tag before it takes target's place, in one rename, so
// target is either the old binary or the new one, never half of either.
// Nothing in the state directory (progress, notes, config) is touched.
func Install(ctx context.Context, tag, target string, log io.Writer) error {
	if !ValidTag(tag) {
		return fmt.Errorf("%q is not a release tag (like v1.2.3)", tag)
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Minute)
	defer cancel()
	name := AssetName(runtime.GOOS, runtime.GOARCH)
	base := Download + "/" + tag + "/"

	fmt.Fprintf(log, "==> fetching the checksums of %s\n", tag)
	sums, err := fetch(ctx, base+"SHA256SUMS", 1<<20)
	if err != nil {
		return err
	}
	want, err := checksum(sums, name)
	if err != nil {
		return fmt.Errorf("%s: %w", tag, err)
	}

	dir := filepath.Dir(target)
	tmp, err := os.CreateTemp(dir, ".awesome_labs-upgrade-*")
	if err != nil {
		return fmt.Errorf("can't write next to %s (%w); reinstall with: awesome_labs install --bin-dir DIR", target, err)
	}
	keep := false
	defer func() {
		if !keep {
			tmp.Close()
			os.Remove(tmp.Name())
		}
	}()

	fmt.Fprintf(log, "==> downloading %s %s\n", name, tag)
	body, err := open(ctx, base+name)
	if err != nil {
		return err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(tmp, h), io.LimitReader(body, maxBinary+1))
	body.Close()
	if err != nil {
		return fmt.Errorf("downloading %s: %w", name, err)
	}
	if n > maxBinary {
		return fmt.Errorf("%s is larger than %d MB; not installing it", name, maxBinary>>20)
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != want {
		return fmt.Errorf("%s does not match SHA256SUMS (got %s, want %s); not installing it", name, got, want)
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmp.Name(), 0o755); err != nil {
		return err
	}
	fmt.Fprintln(log, "==> checksum OK; trying the new binary")
	out, err := probe(ctx, tmp.Name())
	if err != nil {
		return fmt.Errorf("the downloaded binary doesn't run here: %w", err)
	}
	if !strings.HasPrefix(strings.TrimSpace(out), "awesome_labs "+tag) {
		return fmt.Errorf("the downloaded binary reports %q, not %s; not installing it", strings.TrimSpace(out), tag)
	}
	if err := os.Rename(tmp.Name(), target); err != nil {
		return fmt.Errorf("replacing %s: %w", target, err)
	}
	keep = true
	return nil
}

// checksum finds name's hash in a sha256sum listing.
func checksum(sums []byte, name string) (string, error) {
	sc := bufio.NewScanner(bytes.NewReader(sums))
	for sc.Scan() {
		f := strings.Fields(sc.Text())
		if len(f) == 2 && strings.TrimPrefix(f[1], "*") == name {
			if _, err := hex.DecodeString(f[0]); err != nil || len(f[0]) != 64 {
				return "", fmt.Errorf("SHA256SUMS has a malformed line for %s", name)
			}
			return strings.ToLower(f[0]), nil
		}
	}
	return "", fmt.Errorf("no %s in SHA256SUMS: this release has no build for this OS and architecture", name)
}

func open(ctx context.Context, url string) (io.ReadCloser, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "awesome_labs")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("GET %s: %s", url, resp.Status)
	}
	return resp.Body, nil
}

func fetch(ctx context.Context, url string, limit int64) ([]byte, error) {
	body, err := open(ctx, url)
	if err != nil {
		return nil, err
	}
	defer body.Close()
	return io.ReadAll(io.LimitReader(body, limit))
}
