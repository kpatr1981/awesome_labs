// Package book turns the catalogue into a book: for every track, a part with a
// chapter per module and a section per lab (its tutorial, then the lab
// itself), and the hints and solutions at the end of the part, so a reader can
// try a lab before looking. It writes HTML (one page per track, made to be read
// in a browser or printed to PDF) and Markdown (for pandoc and the like).
package book

import (
	"bytes"
	"fmt"
	"html"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/yuin/goldmark"
	"github.com/yuin/goldmark/extension"

	"awesome_labs/internal/exercise"
)

// Options say what to write and where.
type Options struct {
	Dir     string           // output directory; html/ and md/ are made in it
	HTML    bool             // write html/
	MD      bool             // write md/
	Tracks  []string         // only these tracks (all when empty)
	Paths   []*exercise.Path // learning paths, listed in the introduction
	Version string           // printed on the title page
}

// Part is one track of the book.
type Part struct {
	Track    string
	Name     string
	Chapters []*Chapter
}

// Chapter is one module.
type Chapter struct {
	Title string
	Slug  string
	Labs  []*exercise.Exercise
}

// Count is the number of labs in the part.
func (p *Part) Count() int {
	n := 0
	for _, c := range p.Chapters {
		n += len(c.Labs)
	}
	return n
}

// Parts groups the catalogue into parts and chapters, in catalogue order (the
// tracks in exercise.TrackOrder).
func Parts(cat *exercise.Catalog, only []string) []*Part {
	want := map[string]bool{}
	for _, t := range only {
		want[t] = true
	}
	byTrack := map[string]*Part{}
	var seen []string
	for _, e := range cat.Exercises {
		if len(want) > 0 && !want[e.Track] {
			continue
		}
		p := byTrack[e.Track]
		if p == nil {
			p = &Part{Track: e.Track, Name: exercise.TrackName(e.Track)}
			byTrack[e.Track] = p
			seen = append(seen, e.Track)
		}
		if n := len(p.Chapters); n == 0 || p.Chapters[n-1].Title != e.Module {
			p.Chapters = append(p.Chapters, &Chapter{Title: e.Module, Slug: fmt.Sprintf("m%02d-%s", n+1, slug(e.Module))})
		}
		c := p.Chapters[len(p.Chapters)-1]
		c.Labs = append(c.Labs, e)
	}
	var parts []*Part
	done := map[string]bool{}
	for _, t := range append(append([]string{}, exercise.TrackOrder...), seen...) {
		if p := byTrack[t]; p != nil && !done[t] {
			parts = append(parts, p)
			done[t] = true
		}
	}
	return parts
}

// Write writes the book.
func Write(cat *exercise.Catalog, o Options) error {
	parts := Parts(cat, o.Tracks)
	if len(parts) == 0 {
		return fmt.Errorf("no exercises in the tracks given")
	}
	if o.MD {
		if err := writeMD(parts, o); err != nil {
			return err
		}
	}
	if o.HTML {
		if err := writeHTML(parts, o); err != nil {
			return err
		}
	}
	return nil
}

var tierNames = []string{"Beginner", "Intermediate", "Advanced", "Capstone"}

func tierName(e *exercise.Exercise) string { return tierNames[e.Tier()] }

func meta(e *exercise.Exercise) string {
	kind := map[string]string{"build": "build it", "fix": "fix it"}[e.Kind]
	if kind == "" {
		kind = e.Kind
	}
	return fmt.Sprintf("%s · difficulty %d of 5 (%s) · %s", tierName(e), e.Difficulty, exercise.DifficultyLabel(e.Difficulty), kind)
}

var nonWord = regexp.MustCompile(`[^a-z0-9]+`)

func slug(s string) string {
	s = strings.Trim(nonWord.ReplaceAllString(strings.ToLower(s), "-"), "-")
	if len(s) > 40 {
		s = strings.TrimRight(s[:40], "-")
	}
	return s
}

var heading = regexp.MustCompile(`^(#{1,6})(\s)`)

// shiftHeadings moves the ATX headings of md (outside fenced code) so that the
// highest becomes level top, keeping their relative levels (at most 6).
func shiftHeadings(md string, top int) string {
	lines := strings.Split(md, "\n")
	min := 7
	walk(lines, func(i int) {
		if m := heading.FindStringSubmatch(lines[i]); m != nil && len(m[1]) < min {
			min = len(m[1])
		}
	})
	if min == 7 {
		return md
	}
	walk(lines, func(i int) {
		if m := heading.FindStringSubmatch(lines[i]); m != nil {
			l := len(m[1]) - min + top
			if l > 6 {
				l = 6
			}
			lines[i] = strings.Repeat("#", l) + lines[i][len(m[1]):]
		}
	})
	return strings.Join(lines, "\n")
}

// walk calls f with the index of every line outside fenced code blocks.
func walk(lines []string, f func(int)) {
	fence := ""
	for i, l := range lines {
		t := strings.TrimLeft(l, " ")
		if fence != "" {
			if strings.HasPrefix(t, fence) && strings.TrimSpace(strings.TrimLeft(t, fence[:1])) == "" {
				fence = ""
			}
			continue
		}
		if strings.HasPrefix(t, "```") || strings.HasPrefix(t, "~~~") {
			fence = t[:3]
			continue
		}
		f(i)
	}
}

// ---- Markdown ----

func writeMD(parts []*Part, o Options) error {
	dir := filepath.Join(o.Dir, "md")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	var idx bytes.Buffer
	fmt.Fprintf(&idx, "# Awesome Labs: the book\n\n%s\n\n", intro(o.Version))
	for _, p := range parts {
		fmt.Fprintf(&idx, "- [%s](%s.md) (%d labs in %d chapters)\n", p.Name, p.Track, p.Count(), len(p.Chapters))
	}
	if err := os.WriteFile(filepath.Join(dir, "README.md"), idx.Bytes(), 0o644); err != nil {
		return err
	}
	for _, p := range parts {
		var b bytes.Buffer
		fmt.Fprintf(&b, "# %s\n\n", p.Name)
		for i, c := range p.Chapters {
			fmt.Fprintf(&b, "%d. [%s](#%s)\n", i+1, c.Title, c.Slug)
		}
		fmt.Fprintf(&b, "%d. [Hints and solutions](#solutions)\n\n", len(p.Chapters)+1)
		for i, c := range p.Chapters {
			fmt.Fprintf(&b, "<a id=\"%s\"></a>\n\n## Chapter %d. %s\n\n", c.Slug, i+1, c.Title)
			tier := -1
			for _, e := range c.Labs {
				if e.Tier() != tier {
					tier = e.Tier()
					fmt.Fprintf(&b, "*%s*\n\n", tierNames[tier])
				}
				fmt.Fprintf(&b, "- [%s · %s](#%s)\n", e.ID, e.Title, e.ID)
			}
			b.WriteString("\n")
			for _, e := range c.Labs {
				fmt.Fprintf(&b, "<a id=\"%s\"></a>\n\n### %s · %s\n\n*%s*\n\n", e.ID, e.ID, e.Title, meta(e))
				if t := strings.TrimSpace(e.Tutorial); t != "" {
					b.WriteString(shiftHeadings(t, 4) + "\n\n")
				}
				fmt.Fprintf(&b, "#### The lab\n\n%s\n\n", strings.TrimSpace(e.Scenario))
				fmt.Fprintf(&b, "> Try it: `awesome_labs start %s`. Hints and the solution: [%s in the solutions](#solution-%s).\n\n", e.ID, e.ID, e.ID)
			}
		}
		b.WriteString("<a id=\"solutions\"></a>\n\n## Hints and solutions\n\n")
		for _, c := range p.Chapters {
			fmt.Fprintf(&b, "### %s\n\n", c.Title)
			for _, e := range c.Labs {
				fmt.Fprintf(&b, "<a id=\"solution-%s\"></a>\n\n#### %s · %s\n\n", e.ID, e.ID, e.Title)
				if len(e.Hints) > 0 {
					b.WriteString("Hints:\n\n")
					for i, h := range e.Hints {
						fmt.Fprintf(&b, "%d. %s\n", i+1, strings.TrimSpace(h))
					}
					b.WriteString("\n")
				}
				if s := strings.TrimSpace(e.Solution); s != "" {
					b.WriteString("Solution:\n\n" + shiftHeadings(s, 5) + "\n\n")
				}
				fmt.Fprintf(&b, "[Back to the lab](#%s)\n\n", e.ID)
			}
		}
		if err := os.WriteFile(filepath.Join(dir, p.Track+".md"), b.Bytes(), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func intro(version string) string {
	v := ""
	if version != "" {
		v = " This edition was made from awesome_labs " + version + "."
	}
	return "Every lab in awesome_labs starts with a tutorial: the idea, the commands and the usual mistakes. " +
		"This book collects them, track by track and module by module, each followed by its lab. " +
		"Read a tutorial, then do the lab in a real environment with `awesome_labs start ID`, where a check tells you when it works. " +
		"The hints and solutions are at the end of each part, so you can try first." + v
}

// ---- HTML ----

type renderer struct{ md goldmark.Markdown }

func (r renderer) render(src string) string {
	var b bytes.Buffer
	if err := r.md.Convert([]byte(src), &b); err != nil {
		return "<pre>" + html.EscapeString(src) + "</pre>"
	}
	return wrapCode(b.String())
}

var codeBlock = regexp.MustCompile(`(?s)<pre><code(?: class="language-([^"]+)")?>(.*?)</code></pre>`)

// wrapCode rewrites goldmark's code blocks so that every source line is its
// own block: long lines wrap inside the page (no sideways scrolling) with a
// hanging indent, so a wrapped line still reads as one line. The language, if
// the fence named one, becomes a small label above the code.
func wrapCode(h string) string {
	return codeBlock.ReplaceAllStringFunc(h, func(m string) string {
		sm := codeBlock.FindStringSubmatch(m)
		lang, body := sm[1], strings.TrimSuffix(sm[2], "\n")
		var b strings.Builder
		if lang != "" {
			fmt.Fprintf(&b, `<pre class="code" data-lang="%s"><code>`, lang)
		} else {
			b.WriteString(`<pre class="code"><code>`)
		}
		for _, l := range strings.Split(body, "\n") {
			if l == "" {
				l = " "
			}
			b.WriteString(`<span class="ln">` + l + `</span>`)
		}
		b.WriteString(`</code></pre>`)
		return b.String()
	})
}

// dots draws a difficulty of 1..5 as filled and empty dots.
func dots(d int) string {
	if d < 0 {
		d = 0
	}
	if d > 5 {
		d = 5
	}
	return fmt.Sprintf(`<span class="dots" title="difficulty %d of 5 (%s)">%s<span class="off">%s</span></span>`,
		d, exercise.DifficultyLabel(d), strings.Repeat("●", d), strings.Repeat("●", 5-d))
}

func kindName(e *exercise.Exercise) string {
	if k := map[string]string{"build": "build it", "fix": "fix it"}[e.Kind]; k != "" {
		return k
	}
	return e.Kind
}

func writeHTML(parts []*Part, o Options) error {
	dir := filepath.Join(o.Dir, "html")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	r := renderer{goldmark.New(goldmark.WithExtensions(extension.GFM))}
	esc := html.EscapeString

	// the title page
	var b bytes.Buffer
	page(&b, "Awesome Labs: the book")
	b.WriteString(`<main class="cover">`)
	b.WriteString(`<header class="covertitle"><p class="eyebrow">The book</p><h1>Awesome Labs</h1><p class="subtitle">Every tutorial and every lab, track by track</p></header>`)
	b.WriteString(`<div class="intro">` + r.render(intro(o.Version)) + `</div>`)
	total := 0
	for _, p := range parts {
		total += p.Count()
	}
	fmt.Fprintf(&b, `<h2>The parts</h2><p class="muted">%d labs in %d parts.</p><ol class="parts">`, total, len(parts))
	for i, p := range parts {
		fmt.Fprintf(&b, `<li class="card"><a class="cardtitle" href="%s.html"><span class="num">Part %d</span>%s</a><p class="muted">%d labs · %d chapters</p><div class="chapters">`,
			p.Track, i+1, esc(p.Name), p.Count(), len(p.Chapters))
		for j, c := range p.Chapters {
			if j > 0 {
				b.WriteString(` · `)
			}
			fmt.Fprintf(&b, `<a href="%s.html#%s">%s</a>`, p.Track, c.Slug, esc(c.Title))
		}
		b.WriteString(`</div></li>`)
	}
	b.WriteString(`</ol>`)
	partOf := map[string]string{}
	for _, p := range parts {
		for _, c := range p.Chapters {
			for _, e := range c.Labs {
				partOf[e.ID] = p.Track
			}
		}
	}
	if len(o.Paths) > 0 {
		b.WriteString(`<h2>Reading orders</h2><p class="muted">The learning paths of awesome_labs, as reading lists across the parts.</p>`)
		for _, lp := range o.Paths {
			var items []string
			for _, e := range lp.Exercises {
				if t, ok := partOf[e.ID]; ok {
					items = append(items, fmt.Sprintf(`<li><a href="%s.html#%s">%s</a> <span class="id">%s</span></li>`, t, e.ID, esc(e.Title), e.ID))
				}
			}
			if len(items) == 0 {
				continue
			}
			fmt.Fprintf(&b, `<details class="path"><summary><strong>%s</strong> <span class="muted">%d labs · %s</span></summary><ol>%s</ol></details>`,
				esc(lp.Title), len(items), esc(lp.Description), strings.Join(items, ""))
		}
	}
	b.WriteString(`</main></body></html>`)
	if err := os.WriteFile(filepath.Join(dir, "index.html"), b.Bytes(), 0o644); err != nil {
		return err
	}

	for pi, p := range parts {
		var b bytes.Buffer
		page(&b, p.Name+" · Awesome Labs")
		// the contents: a sidebar on screen, each chapter folding out to its labs
		b.WriteString(`<nav class="toc"><a class="home" href="index.html">← Awesome Labs</a>`)
		fmt.Fprintf(&b, `<div class="part"><span class="num">Part %d</span>%s</div>`, pi+1, esc(p.Name))
		for ci, c := range p.Chapters {
			fmt.Fprintf(&b, `<details data-chapter="%s"><summary><a href="#%s"><span class="cn">%d</span>%s</a></summary><ol>`, c.Slug, c.Slug, ci+1, esc(c.Title))
			for _, e := range c.Labs {
				fmt.Fprintf(&b, `<li><a href="#%s">%s</a></li>`, e.ID, esc(e.Title))
			}
			b.WriteString(`</ol></details>`)
		}
		b.WriteString(`<div class="tocsol"><a href="#solutions">Hints and solutions</a></div><div class="nextprev">`)
		if pi > 0 {
			fmt.Fprintf(&b, `<a href="%s.html">← %s</a>`, parts[pi-1].Track, esc(parts[pi-1].Name))
		}
		if pi+1 < len(parts) {
			fmt.Fprintf(&b, `<a href="%s.html">%s →</a>`, parts[pi+1].Track, esc(parts[pi+1].Name))
		}
		b.WriteString(`</div></nav><main>`)
		fmt.Fprintf(&b, `<header class="parttitle"><p class="eyebrow">Part %d</p><h1>%s</h1><p class="muted">%d labs in %d chapters</p></header>`,
			pi+1, esc(p.Name), p.Count(), len(p.Chapters))
		for ci, c := range p.Chapters {
			fmt.Fprintf(&b, `<section class="chapter" id="%s"><h2><span class="num">Chapter %d</span>%s</h2>`, c.Slug, ci+1, esc(c.Title))
			b.WriteString(`<table class="labs"><thead><tr><th>Level</th><th>Lab</th><th>Difficulty</th></tr></thead><tbody>`)
			for _, e := range c.Labs {
				fmt.Fprintf(&b, `<tr><td><span class="pill t%d">%s</span></td><td><a href="#%s">%s</a> <span class="id">%s</span></td><td>%s</td></tr>`,
					e.Tier(), tierName(e), e.ID, esc(e.Title), e.ID, dots(e.Difficulty))
			}
			b.WriteString(`</tbody></table>`)
			for _, e := range c.Labs {
				fmt.Fprintf(&b, `<article class="lab" id="%s"><header class="labhead"><div class="labid">%s</div><h3>%s</h3><div class="badges"><span class="pill t%d">%s</span>%s<span class="pill kind">%s</span>`,
					e.ID, e.ID, esc(e.Title), e.Tier(), tierName(e), dots(e.Difficulty), esc(kindName(e)))
				for _, t := range e.Tags {
					fmt.Fprintf(&b, `<span class="tag">%s</span>`, esc(t))
				}
				b.WriteString(`</div></header>`)
				if t := strings.TrimSpace(e.Tutorial); t != "" {
					b.WriteString(`<section class="tutorial"><p class="label">Tutorial</p>` + r.render(shiftHeadings(t, 4)) + `</section>`)
				}
				fmt.Fprintf(&b, `<section class="scenario"><h4>The lab</h4>%s<p class="try">Try it: <code>awesome_labs start %s</code><a href="#solution-%s">hints and solution →</a></p></section></article>`,
					r.render(strings.TrimSpace(e.Scenario)), e.ID, e.ID)
			}
			b.WriteString(`</section>`)
		}
		b.WriteString(`<section class="chapter solutions" id="solutions"><h2><span class="num">Appendix</span>Hints and solutions</h2>`)
		for _, c := range p.Chapters {
			fmt.Fprintf(&b, `<h3>%s</h3>`, esc(c.Title))
			for _, e := range c.Labs {
				fmt.Fprintf(&b, `<div class="solution" id="solution-%s"><h4><span class="id">%s</span> %s</h4>`, e.ID, e.ID, esc(e.Title))
				if len(e.Hints) > 0 {
					b.WriteString(`<p class="label">Hints</p><ol class="hints">`)
					for _, h := range e.Hints {
						b.WriteString(`<li>` + strings.TrimSpace(r.render(strings.TrimSpace(h))) + `</li>`)
					}
					b.WriteString(`</ol>`)
				}
				if s := strings.TrimSpace(e.Solution); s != "" {
					b.WriteString(`<p class="label">Solution</p>` + r.render(shiftHeadings(s, 5)))
				}
				fmt.Fprintf(&b, `<p class="back"><a href="#%s">↑ back to the lab</a></p></div>`, e.ID)
			}
		}
		b.WriteString(`</section></main><script>` + js + `</script></body></html>`)
		if err := os.WriteFile(filepath.Join(dir, p.Track+".html"), b.Bytes(), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func page(b *bytes.Buffer, title string) {
	fmt.Fprintf(b, "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>%s</title><style>%s</style></head><body>", html.EscapeString(title), css)
}

// js marks the chapter being read in the sidebar and folds its labs out.
const js = `
(function () {
  var links = {};
  document.querySelectorAll('.toc details').forEach(function (d) { links[d.dataset.chapter] = d; });
  var current = null;
  var obs = new IntersectionObserver(function (entries) {
    entries.forEach(function (en) {
      if (!en.isIntersecting) return;
      var d = links[en.target.id];
      if (!d || d === current) return;
      if (current) { current.classList.remove('active'); }
      d.classList.add('active'); d.open = true; current = d;
      var toc = document.querySelector('.toc'), r = d.getBoundingClientRect();
      if (toc && (r.top < 0 || r.top > window.innerHeight - 80)) { toc.scrollTop += r.top - 80; }
    });
  }, { rootMargin: '0px 0px -75% 0px' });
  document.querySelectorAll('section.chapter[id]').forEach(function (s) { obs.observe(s); });
})();
`

const css = `
:root { --fg: #1f2328; --muted: #656d76; --bg: #fbfaf7; --panel: #ffffff; --code: #f4f2ed; --codefg: #24292f; --line: #e2ded5;
  --accent: #1f5f99; --lab: #f0f6ee; --labline: #3d8b4a; --t0: #2e7d32; --t1: #1f5f99; --t2: #8e4ec6; --t3: #b54708;
  --sans: -apple-system, BlinkMacSystemFont, "Segoe UI", "Helvetica Neue", Arial, sans-serif;
  --serif: Charter, "Bitstream Charter", "Iowan Old Style", "Palatino Linotype", Georgia, serif;
  --mono: ui-monospace, "SF Mono", "JetBrains Mono", Menlo, Consolas, monospace; }
@media (prefers-color-scheme: dark) {
  :root { --fg: #e6e3dc; --muted: #9b998f; --bg: #161719; --panel: #1d1f22; --code: #22252a; --codefg: #e1e4e8; --line: #33363b;
    --accent: #8ab8e6; --lab: #1b241d; --labline: #5fae6b; --t0: #6cc070; --t1: #8ab8e6; --t2: #c39ae8; --t3: #f0a35e; }
}
* { box-sizing: border-box; }
html { scroll-padding-top: 1.2rem; -webkit-text-size-adjust: 100%; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 17px/1.65 var(--serif); overflow-wrap: break-word; }
a { color: var(--accent); text-decoration: none; }
a:hover { text-decoration: underline; }
h1, h2, h3, h4, h5, h6 { font-family: var(--sans); line-height: 1.25; letter-spacing: -0.01em; }
h4 { font-size: 1.08rem; margin: 1.8em 0 0.5em; } h5 { font-size: 1rem; margin: 1.5em 0 0.4em; } h6 { font-size: 0.95rem; }
p, ul, ol { margin: 0.7em 0; } li { margin: 0.25em 0; }
blockquote { margin: 1em 0; padding: 0.1em 1em; border-left: 3px solid var(--line); color: var(--muted); }
hr { border: 0; border-top: 1px solid var(--line); margin: 2em 0; }

/* code: never a sideways scrollbar; long lines wrap with a hanging indent */
code { font: 0.84em/1.5 var(--mono); background: var(--code); color: var(--codefg); padding: 0.08em 0.32em; border-radius: 4px; overflow-wrap: anywhere; }
pre.code { background: var(--code); color: var(--codefg); border: 1px solid var(--line); border-radius: 8px; padding: 0.75em 1em; margin: 1em 0;
  white-space: pre-wrap; overflow: visible; font: 0.84em/1.55 var(--mono); }
pre.code code { background: none; padding: 0; font: inherit; color: inherit; display: block; }
pre.code .ln { display: block; white-space: pre-wrap; overflow-wrap: anywhere; padding-left: 2.5ch; text-indent: -2.5ch; }
pre.code[data-lang]::before { content: attr(data-lang); display: block; font: 600 0.72em/1 var(--sans); text-transform: uppercase; letter-spacing: 0.08em;
  color: var(--muted); margin-bottom: 0.6em; }
pre:not(.code) { white-space: pre-wrap; overflow-wrap: anywhere; }

/* tables fit the column: cells wrap instead of scrolling */
table { border-collapse: collapse; margin: 1.1em 0; width: 100%; font: 0.86em/1.5 var(--sans); }
th, td { border: 1px solid var(--line); padding: 0.45em 0.65em; text-align: left; vertical-align: top; overflow-wrap: anywhere; }
th { background: var(--code); font-weight: 600; }
td code, th code { font-size: 0.92em; }

.muted { color: var(--muted); }
.eyebrow, .num { display: block; font: 600 0.75rem/1.2 var(--sans); text-transform: uppercase; letter-spacing: 0.1em; color: var(--muted); margin-bottom: 0.35rem; }
.id { font: 0.78em var(--mono); color: var(--muted); white-space: nowrap; }

/* sidebar */
.toc { position: fixed; top: 0; left: 0; bottom: 0; width: 19rem; overflow-y: auto; padding: 1.2rem 0.9rem 2rem; border-right: 1px solid var(--line);
  background: var(--panel); font: 14px/1.45 var(--sans); }
.toc .home { font-weight: 600; display: block; margin-bottom: 1rem; }
.toc .part { font-weight: 700; font-size: 1.05rem; margin-bottom: 0.8rem; }
.toc details { margin: 0.1rem 0; border-radius: 6px; }
.toc summary { list-style: none; cursor: pointer; padding: 0.3rem 0.4rem; border-radius: 6px; display: flex; }
.toc summary::-webkit-details-marker { display: none; }
.toc summary a { color: var(--fg); display: flex; gap: 0.5rem; }
.toc summary:hover { background: var(--code); }
.toc .cn { color: var(--muted); min-width: 1.4rem; text-align: right; font-variant-numeric: tabular-nums; }
.toc details.active > summary { background: var(--code); }
.toc details.active > summary a { color: var(--accent); font-weight: 600; }
.toc details ol { list-style: none; margin: 0.1rem 0 0.5rem; padding: 0 0 0 2.3rem; font-size: 13px; }
.toc details li { margin: 0.15rem 0; }
.toc details li a { color: var(--muted); } .toc details li a:hover { color: var(--accent); }
.toc .tocsol { margin: 0.8rem 0.4rem 0; font-weight: 600; }
.toc .nextprev { margin: 1.2rem 0.4rem 0; display: flex; flex-direction: column; gap: 0.4rem; }

main { max-width: 50rem; margin: 0 auto; padding: 2.5rem 2rem 6rem; }
.toc + main { margin-left: max(21rem, calc((100% - 50rem + 19rem) / 2)); }
@media (max-width: 1100px) {
  .toc { position: static; width: auto; border-right: 0; border-bottom: 1px solid var(--line); max-height: none; }
  .toc + main { margin-left: auto; }
}
@media (max-width: 600px) { body { font-size: 16px; } main { padding: 1.5rem 1rem 4rem; } }

/* cover */
.covertitle { padding: 2rem 0 1.5rem; border-bottom: 2px solid var(--fg); margin-bottom: 1.5rem; }
.covertitle h1 { font-size: 3rem; margin: 0; } .subtitle { font: 1.25rem/1.4 var(--sans); color: var(--muted); margin: 0.4rem 0 0; }
.parts { list-style: none; padding: 0; display: grid; grid-template-columns: repeat(auto-fill, minmax(15rem, 1fr)); gap: 1rem; }
.card { background: var(--panel); border: 1px solid var(--line); border-radius: 10px; padding: 1rem 1.1rem; margin: 0; }
.cardtitle { font: 700 1.15rem/1.3 var(--sans); color: var(--fg); display: block; }
.card p { margin: 0.3rem 0 0.6rem; font: 0.85rem var(--sans); }
.card .chapters { font: 0.8rem/1.5 var(--sans); color: var(--muted); }
details.path { margin: 0.4rem 0; padding: 0.5rem 0.8rem; border: 1px solid var(--line); border-radius: 8px; background: var(--panel); }
details.path summary { cursor: pointer; font-family: var(--sans); } details.path ol { font-size: 0.92em; }

/* parts, chapters and labs */
.parttitle { border-bottom: 2px solid var(--fg); padding-bottom: 1rem; margin-bottom: 1rem; } .parttitle h1 { font-size: 2.6rem; margin: 0; }
.chapter > h2 { font-size: 2rem; margin: 4.5rem 0 1.2rem; padding-bottom: 0.4rem; border-bottom: 1px solid var(--line); }
table.labs td:first-child { width: 8.5rem; } table.labs td:last-child { width: 7rem; white-space: nowrap; }
.pill { display: inline-block; font: 600 0.72rem/1.6 var(--sans); padding: 0 0.6em; border-radius: 99px; border: 1px solid currentColor; white-space: nowrap; }
.pill.t0 { color: var(--t0); } .pill.t1 { color: var(--t1); } .pill.t2 { color: var(--t2); } .pill.t3 { color: var(--t3); }
.pill.kind { color: var(--muted); }
.dots { color: var(--fg); letter-spacing: 0.1em; font-size: 0.8rem; white-space: nowrap; } .dots .off { color: var(--line); }
.lab { margin-top: 4rem; }
.labhead { border-top: 3px solid var(--fg); padding-top: 0.8rem; }
.labid { font: 600 0.8rem var(--mono); color: var(--muted); }
.labhead h3 { font-size: 1.6rem; margin: 0.15rem 0 0.5rem; }
.badges { display: flex; flex-wrap: wrap; gap: 0.35rem 0.5rem; align-items: center; font: 0.8rem var(--sans); }
.tag { color: var(--muted); font: 0.75rem var(--mono); }
.tag::before { content: "#"; opacity: 0.6; }
.label { font: 700 0.75rem/1.2 var(--sans); text-transform: uppercase; letter-spacing: 0.1em; color: var(--muted); margin: 1.6rem 0 0.4rem; }
.tutorial > :nth-child(2) { margin-top: 0.3rem; }
.scenario { background: var(--lab); border: 1px solid var(--line); border-left: 4px solid var(--labline); border-radius: 8px; padding: 0.3rem 1.3rem 0.6rem; margin-top: 2rem; }
.scenario > h4 { margin-top: 0.9rem; color: var(--labline); text-transform: uppercase; letter-spacing: 0.08em; font-size: 0.8rem; }
.scenario h4 + h4, .scenario h5 { margin-top: 1.2em; }
.scenario pre.code { background: var(--panel); }
.try { display: flex; flex-wrap: wrap; gap: 0.4rem 1rem; align-items: center; font: 0.85rem var(--sans); color: var(--muted); border-top: 1px dashed var(--line); padding-top: 0.6rem; margin-top: 1rem; }
.try a { margin-left: auto; }

/* solutions */
.solutions h3 { margin-top: 3rem; font-size: 1.35rem; border-bottom: 1px solid var(--line); padding-bottom: 0.3rem; }
.solution { margin: 1.6rem 0 2.2rem; padding-left: 1rem; border-left: 3px solid var(--line); }
.solution h4 { margin: 0 0 0.3rem; }
.solution .label { margin-top: 0.9rem; }
.hints li { margin: 0.4em 0; }
.back { font: 0.82rem var(--sans); }

@media print {
  :root { --fg: #000; --muted: #555; --bg: #fff; --panel: #fff; --code: #f5f5f5; --codefg: #000; --line: #bbb; --accent: #000; --lab: #f6f8f5; --labline: #333; }
  body { font-size: 10.5pt; }
  .toc, .back, .nextprev, .try a { display: none; }
  .toc + main, main { margin: 0; max-width: none; padding: 0; }
  .chapter { break-before: page; }
  .labhead, h3, h4, h5 { break-after: avoid; }
  pre.code .ln { break-inside: avoid; }
  table.labs { break-inside: auto; } tr { break-inside: avoid; }
}
`
