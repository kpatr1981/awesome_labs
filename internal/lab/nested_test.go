package lab

import "testing"

func TestNestedSupported(t *testing.T) {
	cases := []struct {
		ver, cpu string
		want     bool
	}{
		{"26.6.2\n", "Apple M3\n", true},
		{"15.0", "Apple M4 Pro", true},
		{"15.3.1", "Apple M10 Max", true},
		{"14.7", "Apple M3", false},
		{"26.1", "Apple M2 Max", false},
		{"26.1", "Apple M1", false},
		{"26.1", "Intel(R) Core(TM) i9", false},
		{"garbage", "Apple M3", false},
	}
	for _, c := range cases {
		if got := nestedSupported(c.ver, c.cpu); got != c.want {
			t.Errorf("nestedSupported(%q, %q) = %v, want %v", c.ver, c.cpu, got, c.want)
		}
	}
}
