package book

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"

	"awesome_labs/internal/exercise"
)

func TestShiftHeadings(t *testing.T) {
	in := "intro\n\n### The idea\n\ntext\n\n```bash\n# a comment, not a heading\n```\n\n#### Deeper\n\n~~~\n## also code\n~~~\n"
	got := shiftHeadings(in, 4)
	for _, want := range []string{"#### The idea", "##### Deeper", "# a comment, not a heading", "## also code"} {
		if !strings.Contains(got, want+"\n") {
			t.Errorf("missing %q in:\n%s", want, got)
		}
	}
	if shiftHeadings("no headings", 4) != "no headings" {
		t.Error("text without headings changed")
	}
	if got := shiftHeadings("## a\n\n##### b", 4); got != "#### a\n\n###### b" {
		t.Errorf("deep headings not capped at 6: %q", got)
	}
}

const mod = `track: %s
module: %s
profile: docker
order: %d
exercises:
- id: %s-001
  title: Second
  difficulty: 3
  kind: fix
  tutorial: "### Idea\n\nRead this."
  scenario: Fix **it**.
  hints: ["Look at ` + "`x`" + `."]
  solution: "Do it."
  setup: "true"
  check: "true"
  solve: "true"
- id: %s-002
  title: First
  difficulty: 1
  kind: build
  tutorial: "Hello."
  scenario: Build it.
  hints: ["Start small."]
  solution: "Build it."
  setup: "true"
  check: "true"
  solve: "true"
`

func catalog(t *testing.T) *exercise.Catalog {
	t.Helper()
	fsys := fstest.MapFS{}
	add := func(file, track, module string, order int, prefix string) {
		fsys["ex/"+file] = &fstest.MapFile{Data: []byte(strings.NewReplacer("%s-001", prefix+"-001", "%s-002", prefix+"-002").Replace(
			strings.Replace(strings.Replace(strings.Replace(mod, "%s", track, 1), "%s", module, 1), "%d", string(rune('0'+order)), 1)))}
	}
	add("git/01.yaml", "git", "Basics", 1, "git")
	add("docker/02.yaml", "docker", "Images", 2, "dka")
	add("docker/01.yaml", "docker", "Containers", 1, "dkb")
	cat, err := exercise.Load(fsys, "ex")
	if err != nil {
		t.Fatal(err)
	}
	return cat
}

func TestPartsAndWrite(t *testing.T) {
	cat := catalog(t)
	parts := Parts(cat, nil)
	if len(parts) != 2 || parts[0].Track != "docker" || parts[1].Track != "git" {
		t.Fatalf("parts not in track order: %+v", parts)
	}
	d := parts[0]
	if len(d.Chapters) != 2 || d.Chapters[0].Title != "Containers" || d.Chapters[1].Title != "Images" || d.Count() != 4 {
		t.Fatalf("docker chapters: %+v", d.Chapters)
	}
	if d.Chapters[0].Labs[0].Title != "First" { // beginner before intermediate
		t.Errorf("labs not in tier order: %s first", d.Chapters[0].Labs[0].Title)
	}
	if only := Parts(cat, []string{"git"}); len(only) != 1 || only[0].Track != "git" {
		t.Errorf("track filter: %+v", only)
	}

	dir := t.TempDir()
	if err := Write(cat, Options{Dir: dir, HTML: true, MD: true, Version: "v9"}); err != nil {
		t.Fatal(err)
	}
	read := func(p string) string {
		b, err := os.ReadFile(filepath.Join(dir, p))
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	h := read("html/docker.html")
	for _, want := range []string{`id="dkb-002"`, `<h4>Idea</h4>`, `<strong>it</strong>`, `id="solution-dkb-001"`, `<code>x</code>`, `href="git.html"`, "awesome_labs start dka-001"} {
		if !strings.Contains(h, want) {
			t.Errorf("docker.html lacks %q", want)
		}
	}
	if !strings.Contains(read("html/index.html"), "v9") {
		t.Error("index.html lacks the version")
	}
	m := read("md/docker.md")
	for _, want := range []string{"## Chapter 1. Containers", "### dkb-001 · Second", "#### Idea", "#### The lab", `<a id="solution-dkb-001"></a>`} {
		if !strings.Contains(m, want) {
			t.Errorf("docker.md lacks %q", want)
		}
	}
	if err := Write(cat, Options{Dir: dir, HTML: true, Tracks: []string{"nope"}}); err == nil {
		t.Error("an unknown track should be an error")
	}
}

func TestWrapCode(t *testing.T) {
	in := "<p>x</p><pre><code class=\"language-bash\">echo a\n\n  echo &lt;b&gt;\n</code></pre><pre><code>plain\n</code></pre>"
	got := wrapCode(in)
	for _, want := range []string{
		`<pre class="code" data-lang="bash"><code><span class="ln">echo a</span><span class="ln"> </span><span class="ln">  echo &lt;b&gt;</span></code></pre>`,
		`<pre class="code"><code><span class="ln">plain</span></code></pre>`,
	} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in:\n%s", want, got)
		}
	}
	if strings.Contains(css, "overflow-x") {
		t.Error("the stylesheet scrolls sideways somewhere (overflow-x)")
	}
}
