package lab

import (
	"testing"
	"testing/fstest"

	"awesome_labs/internal/lima"
)

func TestOutdatedVMs(t *testing.T) {
	m := &Manager{Assets: baseAssets(), User: "alice", StateDir: t.TempDir()}
	env, vm := DockerEnv, DockerEnv.Primary()
	exists := map[string]lima.Instance{vm.Name: {Status: "Stopped"}}

	if m.outdated(env, vm, map[string]lima.Instance{}) {
		t.Error("a VM that doesn't exist is outdated")
	}
	if !m.outdated(env, vm, exists) {
		t.Error("a VM without a record (built by an older awesome_labs) is not outdated")
	}
	if err := m.recordVM(env, vm); err != nil {
		t.Fatal(err)
	}
	if m.outdated(env, vm, exists) {
		t.Error("a VM built from this build's assets is outdated")
	}

	changed := baseAssets()
	changed["vms/bootstrap/docker.sh"] = &fstest.MapFile{Data: []byte("echo pull more images\n")}
	upgraded := &Manager{Assets: changed, User: "alice", StateDir: m.StateDir}
	if !upgraded.outdated(env, vm, exists) {
		t.Error("a VM bootstrapped by the old scripts is not outdated after an upgrade")
	}

	bigger := vm
	bigger.Memory = "8GiB"
	if !m.outdated(env, bigger, exists) {
		t.Error("a VM keeps its old size after the size changed")
	}

	m.forgetVM(vm)
	if !m.outdated(env, vm, exists) {
		t.Error("a forgotten VM is not outdated")
	}
}
