package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os/exec"
	"path/filepath"

	"awesome_labs/internal/update"
)

// upgrade replaces this awesome_labs with the latest release (or --version's),
// leaving the state directory — progress, notes, config — as it is. It runs
// under the app lock, so no other awesome_labs is using the old binary's VMs.
func upgrade(ctx context.Context, args []string, stateDir string, out io.Writer) error {
	fl := flag.NewFlagSet("upgrade", flag.ContinueOnError)
	to := fl.String("version", "", "install this release (e.g. v0.33.0) instead of the latest")
	force := fl.Bool("force", false, "install even if it isn't newer than this build")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if fl.NArg() > 0 {
		return fmt.Errorf("upgrade takes no arguments (did you mean --version %s?)", fl.Arg(0))
	}
	tag := *to
	if tag == "" {
		r, err := update.Latest(ctx)
		if err != nil {
			return fmt.Errorf("checking for a newer release: %w", err)
		}
		tag = r.Tag
	} else if !update.ValidTag(tag) {
		return fmt.Errorf("--version %q: a release tag looks like v1.2.3", tag)
	}
	switch {
	case *force || *to != "":
	case update.Newer(version, tag):
	case version == tag:
		fmt.Fprintf(out, "awesome_labs %s is the latest release; nothing to do\n", version)
		return nil
	default:
		// a build that isn't a release, or newer than the latest one
		fmt.Fprintf(out, "this is awesome_labs %s and the latest release is %s; nothing to do\n", version, tag)
		fmt.Fprintln(out, "(awesome_labs upgrade --force installs the release over this build)")
		return nil
	}
	target, err := update.Executable()
	if err != nil {
		return fmt.Errorf("finding this binary: %w", err)
	}
	fmt.Fprintf(out, "upgrading %s: %s -> %s\n", target, version, tag)
	if err := update.Install(ctx, tag, target, out); err != nil {
		return err
	}
	fmt.Fprintf(out, "\nDone: awesome_labs %s is installed. Your progress, notes and settings in %s are unchanged.\n", tag, stateDir)
	if p, err := exec.LookPath("awesome_labs"); err == nil {
		if r, err := filepath.EvalSymlinks(p); err == nil && r != target {
			fmt.Fprintf(out, "Note: the awesome_labs on your PATH is %s, not the one just upgraded.\n", p)
			fmt.Fprintf(out, "      Run %s install to put the new one there.\n", target)
		}
	}
	fmt.Fprintln(out, "If the new release changes how a lab VM is built, its next start rebuilds it (5–20 minutes);")
	fmt.Fprintln(out, "awesome_labs env prepare docker|k8s|offsec does that now.")
	return nil
}
