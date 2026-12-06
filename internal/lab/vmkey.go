package lab

import (
	"context"
	"os"
	"path/filepath"
	"strings"

	"awesome_labs/internal/lima"
)

// A lab VM carries the same fingerprint as a base (see baseKey): everything
// that shaped it when it was bootstrapped — its template and size, the
// bootstrap scripts, the kit and the pinned versions. The fingerprint is
// recorded on this computer once the VM is bootstrapped or cloned from an
// up-to-date base, and checked before the VM is used again. A VM whose record
// is different, or missing because an older awesome_labs built it, is out of
// date: an upgrade may have added tools or images that it lacks, so ensure
// deletes its environment and builds it again (from the saved copy when that is
// up to date). Lab VMs hold nothing of the user's between exercises, so nothing
// is lost.

func (m *Manager) vmKeyPath(vm VM) string {
	return filepath.Join(m.StateDir, "vm", vm.Name+".key")
}

// recordVM notes that vm was built from what this awesome_labs carries now.
func (m *Manager) recordVM(env Env, vm VM) error {
	key, err := m.baseKey(env, vm)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(m.vmKeyPath(vm)), 0o755); err != nil {
		return err
	}
	return os.WriteFile(m.vmKeyPath(vm), []byte(key+"\n"), 0o644)
}

// forgetVM drops vm's record, for a VM about to be created.
func (m *Manager) forgetVM(vm VM) { _ = os.Remove(m.vmKeyPath(vm)) }

// outdated reports whether vm exists but wasn't built from what this
// awesome_labs carries.
func (m *Manager) outdated(env Env, vm VM, all map[string]lima.Instance) bool {
	if all[vm.Name].Status == "" {
		return false
	}
	key, err := m.baseKey(env, vm)
	if err != nil {
		return false // can't tell; leave the VM alone
	}
	b, err := os.ReadFile(m.vmKeyPath(vm))
	return err != nil || strings.TrimSpace(string(b)) != key
}

// Outdated lists the lab VMs that were built by another version of
// awesome_labs (or with other VM sizes); the next start of their environment
// rebuilds them.
func (m *Manager) Outdated(ctx context.Context) ([]string, error) {
	all, err := lima.List(ctx)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, env := range AllEnvs() {
		for _, vm := range env.VMs {
			if m.outdated(env, vm, all) {
				out = append(out, vm.Name)
			}
		}
	}
	return out, nil
}
