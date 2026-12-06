// awesome_labs — hands-on infrastructure and security labs on local Lima VMs.
package main

import (
	"context"
	"embed"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"

	"awesome_labs/internal/book"
	"awesome_labs/internal/config"
	"awesome_labs/internal/doctor"
	"awesome_labs/internal/exam"
	"awesome_labs/internal/exercise"
	"awesome_labs/internal/install"
	"awesome_labs/internal/lab"
	"awesome_labs/internal/progress"
	"awesome_labs/internal/tui"
	"awesome_labs/internal/update"
	"awesome_labs/internal/web"
)

// version is set at build time (make build / make release); "dev" otherwise.
var version = "dev"

//go:embed all:vms all:exercises learning-paths.yaml
var assets embed.FS

func usage() {
	fmt.Fprint(os.Stderr, `awesome_labs — hands-on infrastructure and security labs on Lima VMs

usage:
  awesome_labs [--addr HOST:PORT] [--no-open]
                                  open the labs in your web browser, with terminals into the lab VMs
                                  (the same as: awesome_labs web ...)
  awesome_labs tui                     the interactive exercise browser in this terminal
  awesome_labs install [--dry-run] [--yes] [--bin-dir DIR]
                                  detect the OS, install Lima and QEMU, and put this binary on your PATH
  awesome_labs status                  the exercise you're working on and the running VMs
  awesome_labs list [filter]           list exercises
  awesome_labs paths [path-id]         learning paths and your progress
  awesome_labs exam [status|history|abandon]  timed exams (start one from the web page's Exam screen)
  awesome_labs show <id>               print scenario (add --solution for the solution)
  awesome_labs start <id>              prepare the lab for an exercise
  awesome_labs check <id>              check your work
  awesome_labs forget <id>             erase your progress on an exercise
  awesome_labs shell [docker|k8s|node01|offsec]  open a shell in a lab VM
  awesome_labs code [docker|k8s|node01|offsec]   work on the lab's /lab in your own VS Code
  awesome_labs sync [docker|k8s|node01|offsec]   mirror a lab VM's /lab into a local folder (VS Code runs this)
  awesome_labs env status|up|prepare|stop|destroy|rebuild|reset|cache [docker|k8s|offsec]
  awesome_labs vms [stop|delete <name|all>]  list lab VMs, or stop/delete them
  awesome_labs verify [-from id] [-record verified.json] [ids or prefixes...]
                                  author tool: setup -> check fails -> solve -> check passes
                                  (-record notes each pass in the verified-content record)
  awesome_labs verify -local [-j N] [-from id] [-rebuild] [-force] [ids or prefixes...]
                                  the same without VMs: each exercise in a throwaway container (docker profile)
  awesome_labs verified [-file verified.json] [-accept [-except ids] [-note text] ids|all] [-prune]
                                  author tool: the release gate: list exercises new or changed since their last pass
  awesome_labs counts [-check] [files...]
                                  author tool: rewrite the exercise counts in README.md and docs/PENDING.md
  awesome_labs book [-o dir] [-format html,md] [tracks...]
                                  write the book: every tutorial and lab, by track and module (default dir: book)
  awesome_labs lint                    validate all exercise files
  awesome_labs notebook <id>           author tool: print the starter notebook start writes for a notebook exercise
  awesome_labs doctor [--fix]          check this machine and awesome_labs for the usual trouble
  awesome_labs version [--check]       this build's version (--check: is a newer release out?)
  awesome_labs upgrade [--version vX.Y.Z] [--force]
                                  replace this binary with the latest release (checked against SHA256SUMS);
                                  progress, notes and settings are kept

environment:
  AWESOME_LABS_EXERCISES=dir           load exercises from disk instead of the built-in set
  AWESOME_LABS_STATE_DIR=dir           keep progress, config and logs there instead of ~/.awesome_labs
                                  (Lima's VMs are not moved; meant for verify -local and tests)
`)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}

func exercisesFS() (fs.FS, string) {
	if dir := os.Getenv("AWESOME_LABS_EXERCISES"); dir != "" {
		return os.DirFS(dir), "."
	}
	return assets, "exercises"
}

func run(args []string) error {
	if len(args) > 0 && args[0] == "install" {
		return install.Run(args[1:], os.Stdin, os.Stdout)
	}
	// the web interface is the default: no command, or only its flags, runs it
	if len(args) == 0 || (strings.HasPrefix(args[0], "-") && args[0] != "-h" && args[0] != "--help") {
		args = append([]string{"web"}, args...)
	}
	fsys, root := exercisesFS()
	cat, err := exercise.Load(fsys, root)
	if err != nil {
		return err
	}
	mgr, err := lab.NewManager(assets)
	if err != nil {
		return err
	}
	// only one awesome_labs changes the VMs and the progress at a time; the
	// read-only commands may run beside it, and so may a shell and the VS Code
	// sync, which only work inside /lab of a running VM
	cmd := args[0]
	switch cmd {
	case "-h", "--help", "help", "lint", "list", "show", "status", "paths", "shell", "code", "sync", "doctor", "version", "notebook", "verified", "counts", "book":
	default:
		if cmd == "verify" && localVerify(args[1:]) {
			break // no VMs: verify -local runs beside the app
		}
		release, err := mgr.LockApp()
		if err != nil {
			return err
		}
		defer release()
	}
	prog, err := progress.Open(mgr.StateDir)
	if err != nil {
		return err
	}
	cfg, err := config.Load(mgr.StateDir)
	if err != nil && cmd != "doctor" { // doctor reports it
		return err
	}
	lab.ApplySizes([2]string{itoa(cfg.Docker.CPUs), cfg.Docker.Memory},
		[2]string{itoa(cfg.ControlPlane.CPUs), cfg.ControlPlane.Memory},
		[2]string{itoa(cfg.Worker.CPUs), cfg.Worker.Memory},
		[2]string{itoa(cfg.Offsec.CPUs), cfg.Offsec.Memory})
	pfs, pfile := fs.FS(assets), "learning-paths.yaml"
	if f := os.Getenv("AWESOME_LABS_PATHS"); f != "" {
		pfs, pfile = os.DirFS(filepath.Dir(f)), filepath.Base(f)
	}
	paths, err := exercise.LoadPaths(pfs, pfile, cat)
	if err != nil {
		return err
	}
	exams := exam.NewStore(mgr.StateDir)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt)
	defer cancel()

	if cmd == "tui" {
		if len(args) > 1 {
			return fmt.Errorf("tui takes no arguments")
		}
		mgr.AutoStop = cfg.AutoStopEnabled()
		notes, err := progress.OpenNotes(mgr.StateDir)
		if err != nil {
			return fmt.Errorf("notes: %w", err)
		}
		return tui.Run(tui.Deps{Catalog: cat, Manager: mgr, Progress: prog, Paths: paths, Exams: exams, Notes: notes,
			OnExit: cfg.ExitAction(), AutoCheck: cfg.AutoCheck, CheckUpdates: cfg.CheckUpdates, Theme: cfg.Theme, Version: version})
	}
	cmd, rest := args[0], args[1:]
	get := func() (*exercise.Exercise, error) {
		if len(rest) == 0 {
			return nil, fmt.Errorf("%s needs an exercise id", cmd)
		}
		ex := cat.Get(rest[0])
		if ex == nil {
			return nil, fmt.Errorf("no exercise %q", rest[0])
		}
		return ex, nil
	}
	switch cmd {
	case "-h", "--help", "help":
		usage()
	case "version":
		fmt.Println("awesome_labs " + version)
		if len(rest) > 0 && rest[0] == "--check" {
			r, err := update.Latest(ctx)
			if err != nil {
				return fmt.Errorf("checking for a newer release: %w", err)
			}
			if update.Newer(version, r.Tag) {
				fmt.Printf("%s is out: %s\nawesome_labs upgrade installs it; your progress is kept\n", r.Tag, r.URL)
			} else {
				fmt.Printf("up to date (latest release: %s)\n", r.Tag)
			}
		}
	case "upgrade":
		return upgrade(ctx, rest, mgr.StateDir, os.Stdout)
	case "doctor":
		if len(rest) > 0 && rest[0] == "--fix" {
			mgr.ClearStaleBusy()
		}
		fmt.Printf("awesome_labs %s — checking this machine\n", version)
		fs := doctor.Check(ctx, mgr, doctor.System(mgr), version)
		if _, err := config.Load(mgr.StateDir); err != nil {
			fs = append(fs, doctor.Finding{Level: doctor.Bad, Title: "the config file has a problem", Detail: err.Error(), Fix: "edit " + config.Path(mgr.StateDir)})
		}
		fmt.Printf("  · logs: %s\n", mgr.LogPath())
		if doctor.Print(os.Stdout, fs) == doctor.Bad {
			return fmt.Errorf("found problems that stop the labs from working")
		}
	case "lint":
		fmt.Printf("%d exercises OK\n", len(cat.Exercises))
		counts := map[string]int{}
		for _, e := range cat.Exercises {
			counts[e.Track+" / "+e.Module]++
		}
		keys := make([]string, 0, len(counts))
		for k := range counts {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			fmt.Printf("  %3d  %s\n", counts[k], k)
		}
	case "list":
		filter := strings.ToLower(strings.Join(rest, " "))
		for _, e := range cat.Exercises {
			line := fmt.Sprintf("%-10s %s %-5s %-42s %s", e.ID, stars(e.Difficulty), e.Kind, e.Title, e.Module)
			if filter == "" || strings.Contains(strings.ToLower(line), filter) {
				fmt.Printf("%s %s\n", prog.Get(e.ID).Mark(), line)
			}
		}
	case "show":
		ex, err := get()
		if err != nil {
			return err
		}
		fmt.Printf("# %s — %s\n%s · %s · %s\n\n%s\n", ex.ID, ex.Title, ex.Module, exercise.DifficultyLabel(ex.Difficulty), ex.Kind, ex.Scenario)
		if ex.Tutorial != "" {
			fmt.Printf("\n## Before you start\n\n%s\n", ex.Tutorial)
		}
		if len(rest) > 1 && rest[1] == "--solution" {
			fmt.Printf("\n## Solution\n\n%s\n", ex.Solution)
		}
	case "start":
		ex, err := get()
		if err != nil {
			return err
		}
		mgr.AutoStop = cfg.AutoStopEnabled()
		if err := mgr.Start(ctx, ex, os.Stdout); err != nil {
			return err
		}
		prog.MarkStarted(ex.ID)
		fmt.Printf("\n%s\n\nOpen a shell with: awesome_labs shell %s\n", ex.Scenario, ex.Profile)
	case "check":
		ex, err := get()
		if err != nil {
			return err
		}
		// every start resets the VMs, so they hold the lab of the exercise set
		// up last: checking another one grades the wrong lab, and a pass
		// would mark it solved without it ever being done
		if err := checkable(mgr, ex); err != nil {
			return err
		}
		ok, err := mgr.Check(ctx, ex, os.Stdout)
		if err != nil {
			return err
		}
		prog.RecordCheck(ex.ID, ok)
		if !ok {
			os.Exit(1)
		}
		mgr.AutoStop = cfg.AutoStopEnabled()
		if err := mgr.StopAfterPass(ctx, ex, os.Stdout); err != nil {
			return err
		}
	case "forget":
		ex, err := get()
		if err != nil {
			return err
		}
		if prog.Get(ex.ID).IsZero() {
			fmt.Printf("no progress recorded for %s\n", ex.ID)
			return nil
		}
		prog.Reset(ex.ID)
		mgr.ForgetHistory(ex.ID)
		fmt.Printf("forgot progress on %s\n", ex.ID)
	case "notebook":
		ex, err := get()
		if err != nil {
			return err
		}
		if !ex.Notebook {
			return fmt.Errorf("%s isn't in a notebook module", ex.ID)
		}
		_, err = os.Stdout.Write(append(exercise.StarterNotebook(ex), '\n'))
		return err
	case "solve":
		ex, err := get()
		if err != nil {
			return err
		}
		return mgr.Solve(ctx, ex, os.Stdout)
	case "shell":
		target := "docker"
		if len(rest) > 0 {
			target = rest[0]
		}
		env := lab.DockerEnv
		worker := false
		switch target {
		case "k8s", "controlplane", "cp":
			env = lab.K8sEnv
		case "node01", "worker":
			env, worker = lab.K8sEnv, true
		case "offsec":
			env = lab.OffsecEnv
		}
		c := mgr.ShellCommand(env, worker)
		return c.Run()
	case "code", "sync":
		name := ""
		if len(rest) > 0 {
			name = rest[0]
		} else if a, ok := mgr.Active(); ok { // default: where the exercise you're on runs
			name = lab.CodeTargetOf(lab.EnvFor(a.Profile)).Name
		}
		t, err := lab.CodeTargetFor(name)
		if err != nil {
			return err
		}
		if cmd == "sync" {
			sctx, stop := signal.NotifyContext(ctx, syscall.SIGTERM) // the app's Stop VS Code
			defer stop()
			return mgr.SyncLab(sctx, t, os.Stdout)
		}
		ws, err := mgr.OpenInCode(t)
		if err != nil {
			return err
		}
		fmt.Printf("opened %s in VS Code\n", ws)
		fmt.Printf("  %s mirrors %s:/lab both ways while the window is open (task \"awesome_labs: sync /lab\";\n", mgr.CodeDir(t), t.VM.Hostname)
		fmt.Printf("  allow it if VS Code asks), and its terminal opens in the VM.\n")
		if !mgr.VMRunning(t.Env, t.Worker) {
			fmt.Printf("  %s isn't running yet: the folder fills in once it is (awesome_labs start <id>).\n", t.VM.Hostname)
		}
		return nil
	case "status":
		return statusCmd(ctx, cat, mgr, prog)
	case "vms":
		return vmsCmd(ctx, mgr, rest)
	case "paths":
		return pathsCmd(paths, prog, rest)
	case "exam":
		return examCmd(exams, cat, rest)
	case "env":
		return envCmd(ctx, mgr, rest)
	case "verify":
		return verify(ctx, cat, mgr, rest)
	case "verified":
		return verifiedCmd(cat, rest)
	case "counts":
		return countsCmd(cat, rest)
	case "book":
		return bookCmd(cat, paths, rest)
	case "web":
		notes, err := progress.OpenNotes(mgr.StateDir)
		if err != nil {
			return fmt.Errorf("notes: %w", err)
		}
		return webCmd(web.Deps{Catalog: cat, Manager: mgr, Progress: prog, Notes: notes, Paths: paths, Exams: exams,
			Version: version, OnExit: cfg.ExitAction(), AutoStop: cfg.AutoStopEnabled()}, rest)
	default:
		usage()
		return fmt.Errorf("unknown command %q", cmd)
	}
	return nil
}

// webCmd serves the web interface until ctrl+c, then treats the lab VMs the
// way leaving the terminal UI does (on_exit). A second ctrl+c leaves them as
// they are, and so does stopping while an operation runs or failing to start.
func webCmd(d web.Deps, args []string) error {
	fset := flag.NewFlagSet("web", flag.ContinueOnError)
	addr := fset.String("addr", "127.0.0.1:7681", "address to listen on (a non-loopback one exposes the lab shells to the network)")
	noOpen := fset.Bool("no-open", false, "don't open the browser")
	if err := fset.Parse(args); err != nil {
		return err
	}
	srv, err := web.Listen(d, web.Options{Addr: *addr, Open: !*noOpen, Out: os.Stdout})
	if err != nil {
		return err // nothing ran: the VMs are as they were
	}
	// one handler for both presses, registered before serving: the first stops
	// the server, the second skips (or interrupts) the cleanup
	sigs := make(chan os.Signal, 2)
	signal.Notify(sigs, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sigs)
	serve, stopServe := context.WithCancel(context.Background())
	defer stopServe()
	cleanup, abort := context.WithCancel(context.Background())
	defer abort()
	go func() {
		<-sigs
		stopServe()
		<-sigs
		abort()
	}()
	busy, err := srv.Serve(serve)
	d.Manager.StopAllCode()
	switch {
	case busy:
		fmt.Println("an operation was running: leaving the lab VMs as they are")
		return err
	case cleanup.Err() != nil:
		fmt.Println("leaving the lab VMs as they are")
		return err
	}
	switch srv.ExitAction() {
	case "keep":
		fmt.Println("leaving the lab VMs running (on_exit: keep)")
	case "stop":
		fmt.Println("stopping the lab VMs (on_exit: stop) — ctrl+c again leaves them as they are")
		if e := d.Manager.StopAll(cleanup, os.Stdout); e != nil && cleanup.Err() == nil {
			return e
		}
	default:
		fmt.Println("deleting every lab VM (on_exit: delete) — ctrl+c again leaves them as they are")
		if e := d.Manager.DeleteAll(cleanup, os.Stdout); e != nil && cleanup.Err() == nil {
			return e
		}
	}
	return err
}

// checkable refuses a check of an exercise whose lab is not the one set up.
func checkable(mgr *lab.Manager, ex *exercise.Exercise) error {
	a, ok := mgr.Active()
	switch {
	case !ok:
		return fmt.Errorf("no lab is set up — run: awesome_labs start %s", ex.ID)
	case a.ID != ex.ID:
		return fmt.Errorf("the VMs hold the lab of %s, not %s — check %s, or run: awesome_labs start %s", a.ID, ex.ID, a.ID, ex.ID)
	}
	return nil
}

func statusCmd(ctx context.Context, cat *exercise.Catalog, mgr *lab.Manager, prog *progress.Store) error {
	if a, ok := mgr.Active(); ok {
		title := ""
		if ex := cat.Get(a.ID); ex != nil {
			title = ex.Title
		}
		e := prog.Get(a.ID)
		fmt.Printf("working on  %s — %s\n            started %s · %d checks · %d hints\n",
			a.ID, title, a.Since.Format("2006-01-02 15:04"), e.Checks, e.HintsUsed)
		fmt.Printf("            awesome_labs check %s · awesome_labs shell %s\n", a.ID, a.Profile)
	} else {
		fmt.Println("working on  nothing — start an exercise with: awesome_labs start <id>")
	}
	vms, err := mgr.VMs(ctx)
	if err != nil {
		return err
	}
	fmt.Println()
	printVMs(vms, true)
	return nil
}

func printVMs(vms []lab.VMInfo, runningOnly bool) {
	n, cpus, mem := 0, 0, int64(0)
	for _, v := range vms {
		if v.Running() {
			n, cpus, mem = n+1, cpus+v.CPUs, mem+v.Memory
		}
	}
	if runningOnly && n == 0 {
		fmt.Println("no lab VMs running")
		return
	}
	fmt.Printf("%-14s %-24s %-11s %4s %7s\n", "VM", "ENVIRONMENT", "STATUS", "CPU", "MEMORY")
	for _, v := range vms {
		if runningOnly && !v.Running() {
			continue
		}
		st, env := v.Status, v.Env
		if st == "" {
			st = "not created"
		}
		if env == "" {
			env = "(stray)"
		}
		cpu := "-"
		if v.CPUs > 0 {
			cpu = fmt.Sprint(v.CPUs)
		}
		fmt.Printf("%-14s %-24s %-11s %4s %7s\n", v.Name, env, st, cpu, v.MemoryLabel())
	}
	fmt.Printf("\n%d running · %d CPU · %.0f GiB\n", n, cpus, float64(mem)/(1<<30))
}

func vmsCmd(ctx context.Context, mgr *lab.Manager, args []string) error {
	if len(args) == 0 || args[0] == "list" {
		vms, err := mgr.VMs(ctx)
		if err != nil {
			return err
		}
		printVMs(vms, false)
		return nil
	}
	action := args[0]
	if action != "stop" && action != "delete" {
		return fmt.Errorf("unknown vms action %q (stop|delete)", action)
	}
	if len(args) < 2 {
		return fmt.Errorf("vms %s needs a VM name or all", action)
	}
	target := args[1]
	if target == "all" {
		if action == "stop" {
			return mgr.StopAll(ctx, os.Stdout)
		}
		return mgr.DeleteAll(ctx, os.Stdout)
	}
	vms, err := mgr.VMs(ctx)
	if err != nil {
		return err
	}
	for _, v := range vms {
		if v.Name != target {
			continue
		}
		if v.Status == "" {
			return fmt.Errorf("%s is not created", target)
		}
		if action == "stop" {
			if !v.Running() {
				fmt.Printf("%s is already %s\n", target, strings.ToLower(v.Status))
				return nil
			}
			return mgr.StopVM(ctx, target, os.Stdout)
		}
		return mgr.DeleteVM(ctx, target, os.Stdout)
	}
	return fmt.Errorf("no lab VM %q (see: awesome_labs vms)", target)
}

func stars(d int) string { return strings.Repeat("★", d) + strings.Repeat("☆", 5-d) }

func envCmd(ctx context.Context, mgr *lab.Manager, args []string) error {
	if len(args) == 0 {
		args = []string{"status"}
	}
	envs := lab.AllEnvs()
	if len(args) > 1 {
		switch args[1] {
		case "docker":
			envs = []lab.Env{lab.DockerEnv}
		case "k8s", "kubernetes":
			envs = []lab.Env{lab.K8sEnv}
		case "offsec":
			envs = []lab.Env{lab.OffsecEnv}
		default:
			return fmt.Errorf("unknown environment %q (docker|k8s|offsec)", args[1])
		}
	}
	mgr.Verbose = os.Getenv("AWESOME_LABS_VERBOSE") != ""
	if args[0] == "cache" && len(args) == 1 {
		fmt.Print(mgr.CacheSummary())
		fmt.Println("fill it with: awesome_labs env cache docker|k8s|offsec")
		return nil
	}
	for _, env := range envs {
		var err error
		switch args[0] {
		case "status":
			fmt.Printf("%-20s %s\n", env.Title, mgr.EnvStatus(ctx, env))
		case "up":
			err = mgr.Ensure(ctx, env, os.Stdout)
		case "stop":
			err = mgr.Stop(ctx, env, os.Stdout)
		case "destroy":
			err = mgr.Destroy(ctx, env, os.Stdout)
		case "rebuild":
			err = mgr.Rebuild(ctx, env, os.Stdout)
		case "prepare":
			err = mgr.Prepare(ctx, env, os.Stdout)
		case "reset":
			err = mgr.Reset(ctx, env, os.Stdout)
		case "cache":
			err = mgr.CacheEnv(ctx, env, os.Stdout)
		default:
			return fmt.Errorf("unknown env action %q", args[0])
		}
		if err != nil {
			return err
		}
	}
	return nil
}

// verify runs each exercise end to end: setup, check must fail, solve, check must pass.
func verify(ctx context.Context, cat *exercise.Catalog, mgr *lab.Manager, args []string) error {
	if localVerify(args) {
		return verifyLocal(ctx, cat, mgr.StateDir, args)
	}
	fset := flag.NewFlagSet("verify", flag.ContinueOnError)
	from := fset.String("from", "", "start at this exercise id")
	record := fset.String("record", "", "note each exercise that passes in this verified-content record (e.g. "+defaultRecord+")")
	if err := fset.Parse(args); err != nil {
		return err
	}
	match := func(id string) bool {
		if fset.NArg() == 0 {
			return true
		}
		for _, p := range fset.Args() {
			if strings.HasPrefix(id, p) {
				return true
			}
		}
		return false
	}
	logf, err := os.Create(mgr.StateDir + "/logs/verify-" + time.Now().Format("20060102-150405") + ".log")
	if err != nil {
		return err
	}
	defer logf.Close()
	mgr.HoldEnvs = true // a TUI's auto-stop must not pull VMs out from under us
	defer mgr.Release()
	started := *from == ""
	var failed []string
	n := 0
	for _, ex := range cat.Exercises {
		if !started {
			started = ex.ID == *from
		}
		if !started || !match(ex.ID) {
			continue
		}
		n++
		t0 := time.Now()
		fmt.Printf("%-10s %-50s ", ex.ID, trunc(ex.Title, 50))
		fmt.Fprintf(logf, "\n\n######## %s %s\n", ex.ID, ex.Title)
		// a hung step (a wait without a timeout in some script) must not stall the whole run
		limit := 25 * time.Minute
		if ex.Destructive {
			limit = 50 * time.Minute
		}
		exCtx, cancel := context.WithTimeout(ctx, limit)
		res := verifyOne(exCtx, mgr, ex, logf)
		timedOut := exCtx.Err() != nil
		cancel()
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if timedOut {
			res = "timed out"
			fmt.Fprintf(logf, "TIMED OUT after %s\n", limit)
		}
		fmt.Printf("%-28s %4.0fs\n", res, time.Since(t0).Seconds())
		if res != "ok" {
			failed = append(failed, ex.ID+" ("+res+")")
		} else if *record != "" {
			if err := recordPass(*record, ex); err != nil {
				fmt.Fprintln(os.Stderr, "recording the pass:", err)
			}
		}
	}
	fmt.Printf("\n%d verified, %d failed\n", n, len(failed))
	for _, f := range failed {
		fmt.Println("  FAIL", f)
	}
	fmt.Println("log:", logf.Name())
	if len(failed) > 0 {
		return fmt.Errorf("verification failed")
	}
	return nil
}

func verifyOne(ctx context.Context, mgr *lab.Manager, ex *exercise.Exercise, log io.Writer) string {
	if err := mgr.Start(ctx, ex, log); err != nil {
		fmt.Fprintln(log, "START ERROR:", err)
		return "setup error"
	}
	ok, err := mgr.Check(ctx, ex, log)
	if err != nil {
		return "check error"
	}
	if ok {
		return "passes before solving"
	}
	if err := mgr.Solve(ctx, ex, log); err != nil {
		fmt.Fprintln(log, "SOLVE ERROR:", err)
		return "solve error"
	}
	ok, err = mgr.Check(ctx, ex, log)
	if err != nil {
		return "check error"
	}
	if !ok {
		return "fails after solving"
	}
	return "ok"
}

func trunc(s string, n int) string {
	if len([]rune(s)) <= n {
		return s
	}
	return string([]rune(s)[:n-1]) + "…"
}

func itoa(n int) string {
	if n <= 0 {
		return ""
	}
	return fmt.Sprint(n)
}

func pathsCmd(paths []*exercise.Path, prog *progress.Store, args []string) error {
	for _, p := range paths {
		if len(args) > 0 && args[0] != p.ID {
			continue
		}
		ids := make([]string, len(p.Exercises))
		for i, e := range p.Exercises {
			ids[i] = e.ID
		}
		solved, _ := prog.Counts(ids)
		fmt.Printf("%-22s %3d/%-3d %s\n%22s %s\n", p.ID, solved, len(ids), p.Title, "", p.Description)
		if len(args) > 0 {
			for _, e := range p.Exercises {
				fmt.Printf("  %s %-10s %s %s\n", prog.Get(e.ID).Mark(), e.ID, stars(e.Difficulty), e.Title)
			}
		}
	}
	return nil
}

func examCmd(store *exam.Store, cat *exercise.Catalog, args []string) error {
	action := "status"
	if len(args) > 0 {
		action = args[0]
	}
	switch action {
	case "status":
		e := store.Current()
		if e == nil {
			fmt.Println("no exam running — start one from the UI (press X)")
			return nil
		}
		p, n, _ := e.Score()
		fmt.Printf("%s — %s left, %d/%d passed so far\n", e.Title, exam.FormatDuration(e.Remaining()), p, n)
		for i, q := range e.Questions {
			mark := "·"
			if q.Passed {
				mark = "✔"
			} else if q.Checks > 0 {
				mark = "✘"
			}
			t := ""
			if ex := cat.Get(q.ID); ex != nil {
				t = ex.Title
			}
			fmt.Printf("  %2d. %s %-10s %s\n", i+1, mark, q.ID, t)
		}
	case "history":
		for _, e := range store.History() {
			p, n, sc := e.Score()
			res := "FAIL"
			switch {
			case e.Abandoned:
				res = "ABANDONED"
			case e.Pass():
				res = "PASS"
			}
			fmt.Printf("%s  %-40s %2d/%-2d %3.0f%%  %s  %s\n", e.Started.Format("2006-01-02 15:04"), e.Title, p, n, sc*100, res, exam.FormatDuration(e.TimeUsed()))
		}
	case "abandon":
		if e := store.Current(); e != nil {
			e.Abandoned = true
			return store.Finish(e)
		}
	default:
		return fmt.Errorf("unknown exam action %q", action)
	}
	return nil
}

func bookCmd(cat *exercise.Catalog, paths []*exercise.Path, args []string) error {
	fset := flag.NewFlagSet("book", flag.ContinueOnError)
	out := fset.String("o", "book", "output directory (html/ and md/ are written in it)")
	format := fset.String("format", "html,md", "what to write: html, md or both")
	if err := fset.Parse(args); err != nil {
		return err
	}
	o := book.Options{Dir: *out, Tracks: fset.Args(), Paths: paths, Version: version}
	for _, f := range strings.Split(*format, ",") {
		switch strings.TrimSpace(f) {
		case "html":
			o.HTML = true
		case "md", "markdown":
			o.MD = true
		default:
			return fmt.Errorf("book: unknown format %q (html, md)", f)
		}
	}
	if err := book.Write(cat, o); err != nil {
		return err
	}
	if o.HTML {
		fmt.Printf("book: open %s\n", filepath.Join(*out, "html", "index.html"))
	}
	if o.MD {
		fmt.Printf("book: Markdown in %s\n", filepath.Join(*out, "md"))
	}
	return nil
}
