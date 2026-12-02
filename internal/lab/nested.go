package lab

import (
	"os"
	"os/exec"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
)

var (
	nestedOnce sync.Once
	nestedOK   bool
)

// NestedVirt reports whether the Docker host VM gets nested virtualization (/dev/kvm inside
// it), which the Firecracker labs need. Lima offers it with Apple's Virtualization.framework
// on Apple M3 or newer running macOS 15 or newer. AWESOME_LABS_NESTED=0 turns it off, =1 on.
func NestedVirt() bool {
	nestedOnce.Do(func() {
		switch os.Getenv("AWESOME_LABS_NESTED") {
		case "0":
			return
		case "1":
			nestedOK = true
			return
		}
		if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
			return
		}
		ver, err := exec.Command("sw_vers", "-productVersion").Output()
		if err != nil {
			return
		}
		cpu, err := exec.Command("sysctl", "-n", "machdep.cpu.brand_string").Output()
		if err != nil {
			return
		}
		nestedOK = nestedSupported(string(ver), string(cpu))
	})
	return nestedOK
}

var appleChip = regexp.MustCompile(`Apple M(\d+)`)

// nestedSupported decides from `sw_vers -productVersion` and the CPU brand string.
func nestedSupported(macVersion, cpuBrand string) bool {
	major, err := strconv.Atoi(strings.SplitN(strings.TrimSpace(macVersion), ".", 2)[0])
	if err != nil || major < 15 {
		return false
	}
	m := appleChip.FindStringSubmatch(cpuBrand)
	if m == nil {
		return false
	}
	gen, err := strconv.Atoi(m[1])
	return err == nil && gen >= 3
}
