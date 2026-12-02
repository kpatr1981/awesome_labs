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
	return b.String()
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
	b.WriteString(`<h1>Awesome Labs</h1><p class="subtitle">The book: every tutorial, every lab</p>`)
	b.WriteString(r.render(intro(o.Version)))
	total := 0
	for _, p := range parts {
		total += p.Count()
	}
	fmt.Fprintf(&b, `<h2>The parts</h2><p class="muted">%d labs in %d parts.</p><ol class="parts">`, total, len(parts))
	for _, p := range parts {
		fmt.Fprintf(&b, `<li><a href="%s.html">%s</a> <span class="muted">%d labs, %d chapters</span><div class="chapters">`, p.Track, esc(p.Name), p.Count(), len(p.Chapters))
		for i, c := range p.Chapters {
			if i > 0 {
				b.WriteString(" · ")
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
					items = append(items, fmt.Sprintf(`<li><a href="%s.html#%s">%s</a> %s</li>`, t, e.ID, e.ID, esc(e.Title)))
				}
			}
			if len(items) == 0 {
				continue
			}
			fmt.Fprintf(&b, `<details><summary><strong>%s</strong> <span class="muted">%d labs: %s</span></summary><ol class="path">%s</ol></details>`,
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
		// the contents, a sidebar on screen
		b.WriteString(`<nav class="toc"><a class="home" href="index.html">Awesome Labs</a>`)
		fmt.Fprintf(&b, `<div class="part">Part %d. %s</div><ol>`, pi+1, esc(p.Name))
		for _, c := range p.Chapters {
			fmt.Fprintf(&b, `<li><a href="#%s">%s</a></li>`, c.Slug, esc(c.Title))
		}
		b.WriteString(`<li><a href="#solutions">Hints and solutions</a></li></ol><div class="nextprev">`)
		if pi > 0 {
			fmt.Fprintf(&b, `<a href="%s.html">← %s</a>`, parts[pi-1].Track, esc(parts[pi-1].Name))
		}
		if pi+1 < len(parts) {
			fmt.Fprintf(&b, `<a href="%s.html">%s →</a>`, parts[pi+1].Track, esc(parts[pi+1].Name))
		}
		b.WriteString(`</div></nav><main>`)
		fmt.Fprintf(&b, `<header class="parttitle"><p class="muted">Part %d</p><h1>%s</h1><p class="muted">%d labs in %d chapters</p></header>`,
			pi+1, esc(p.Name), p.Count(), len(p.Chapters))
		for ci, c := range p.Chapters {
			fmt.Fprintf(&b, `<section class="chapter" id="%s"><h2><span class="num">Chapter %d</span>%s</h2><div class="labs">`, c.Slug, ci+1, esc(c.Title))
			tier := -1
			for _, e := range c.Labs {
				if e.Tier() != tier {
					if tier >= 0 {
						b.WriteString(`</ul>`)
					}
					tier = e.Tier()
					fmt.Fprintf(&b, `<h4>%s</h4><ul>`, tierNames[tier])
				}
				fmt.Fprintf(&b, `<li><a href="#%s">%s</a> <span class="id">%s</span></li>`, e.ID, esc(e.Title), e.ID)
			}
			b.WriteString(`</ul></div>`)
			for _, e := range c.Labs {
				fmt.Fprintf(&b, `<article class="lab" id="%s"><h3><span class="id">%s</span> %s</h3><p class="meta">%s`, e.ID, e.ID, esc(e.Title), esc(meta(e)))
				for _, t := range e.Tags {
					fmt.Fprintf(&b, ` <span class="tag">%s</span>`, esc(t))
				}
				b.WriteString(`</p>`)
				if t := strings.TrimSpace(e.Tutorial); t != "" {
					b.WriteString(`<div class="tutorial">` + r.render(shiftHeadings(t, 4)) + `</div>`)
				}
				fmt.Fprintf(&b, `<div class="scenario"><h4>The lab</h4>%s<p class="try">Try it: <code>awesome_labs start %s</code> · <a href="#solution-%s">hints and solution</a></p></div></article>`,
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
		b.WriteString(`</section></main></body></html>`)
		if err := os.WriteFile(filepath.Join(dir, p.Track+".html"), b.Bytes(), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func page(b *bytes.Buffer, title string) {
	fmt.Fprintf(b, "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"><title>%s</title><style>%s</style></head><body>", html.EscapeString(title), css)
}

const css = `
:root { --fg: #1d1d1f; --muted: #6b6b70; --bg: #fdfcfa; --code: #f3f1ec; --line: #e3e0d8; --accent: #2f5d8a; --try: #eef4ea; }
@media (prefers-color-scheme: dark) {
  :root { --fg: #e6e4df; --muted: #9a9893; --bg: #18191b; --code: #232528; --line: #34363a; --accent: #8fb6dd; --try: #1f2a22; }
}
* { box-sizing: border-box; }
html { scroll-padding-top: 1rem; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 17px/1.6 Charter, "Bitstream Charter", "Iowan Old Style", Georgia, serif; }
a { color: var(--accent); text-decoration: none; }
a:hover { text-decoration: underline; }
code, pre { font: 0.86em/1.5 ui-monospace, "SF Mono", Menlo, Consolas, monospace; }
code { background: var(--code); padding: 0.05em 0.3em; border-radius: 3px; }
pre { background: var(--code); padding: 0.8em 1em; border-radius: 6px; overflow-x: auto; border: 1px solid var(--line); }
pre code { background: none; padding: 0; font-size: 1em; }
table { border-collapse: collapse; margin: 1em 0; font-size: 0.92em; display: block; overflow-x: auto; }
th, td { border: 1px solid var(--line); padding: 0.35em 0.6em; text-align: left; vertical-align: top; }
th { background: var(--code); }
h1, h2, h3, h4, h5, h6 { font-family: -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; line-height: 1.25; }
h4 { margin-top: 1.6em; } h5 { font-size: 1em; margin-top: 1.4em; }
.muted { color: var(--muted); }
.toc { position: fixed; top: 0; left: 0; bottom: 0; width: 18rem; overflow-y: auto; padding: 1.2rem 1rem; border-right: 1px solid var(--line);
  font: 14px/1.45 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; }
.toc .home { font-weight: 600; }
.toc .part { margin: 0.8rem 0 0.4rem; color: var(--muted); }
.toc ol { padding-left: 1.3rem; margin: 0; } .toc li { margin: 0.2rem 0; }
.toc .nextprev { margin-top: 1rem; display: flex; flex-direction: column; gap: 0.3rem; }
main { max-width: 46rem; margin: 0 auto; padding: 2rem 1.5rem 6rem; }
.toc + main { margin-left: max(19.5rem, calc((100% - 46rem) / 2)); }
@media (max-width: 1000px) { .toc { position: static; width: auto; border-right: 0; border-bottom: 1px solid var(--line); } .toc + main { margin-left: auto; } }
.cover h1 { font-size: 2.6rem; margin-bottom: 0; } .subtitle { font-size: 1.25rem; color: var(--muted); margin-top: 0.3rem; }
.parts > li { margin: 0.9rem 0; } .chapters { font-size: 0.88em; color: var(--muted); }
details { margin: 0.5rem 0; } .path { font-size: 0.92em; }
.parttitle { border-bottom: 2px solid var(--fg); margin-bottom: 2rem; } .parttitle h1 { font-size: 2.4rem; margin: 0.2rem 0; }
.chapter > h2 { font-size: 1.9rem; margin-top: 4rem; border-bottom: 1px solid var(--line); padding-bottom: 0.3rem; }
.num { display: block; font-size: 0.55em; color: var(--muted); font-weight: 500; text-transform: uppercase; letter-spacing: 0.06em; }
.labs { font-size: 0.92em; } .labs h4 { margin: 1em 0 0.2em; font-size: 0.95em; color: var(--muted); } .labs ul { margin: 0; }
.id { font: 0.78em ui-monospace, Menlo, monospace; color: var(--muted); }
.lab { margin-top: 3.5rem; }
.lab > h3 { font-size: 1.45rem; margin-bottom: 0.2rem; }
.meta { margin-top: 0; font: 13px/1.6 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; color: var(--muted); }
.tag { border: 1px solid var(--line); border-radius: 9px; padding: 0 0.45em; margin-left: 0.15em; white-space: nowrap; }
.scenario { background: var(--try); border-radius: 8px; padding: 0.2rem 1.2rem 0.4rem; margin-top: 1.6rem; border-left: 4px solid var(--accent); }
.scenario h4 { margin-top: 0.9rem; }
.try { font-size: 0.9em; color: var(--muted); }
.solutions h3 { margin-top: 2.5rem; font-size: 1.3rem; }
.solution { margin: 1.5rem 0 2rem; } .solution h4 { margin-bottom: 0.3rem; }
.label { font-weight: 600; margin: 0.8em 0 0.2em; font-family: -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; font-size: 0.9em; }
.back { font-size: 0.85em; }
@media print {
  :root { --fg: #000; --muted: #555; --bg: #fff; --code: #f4f4f4; --line: #ccc; --accent: #000; --try: #f5f7f3; }
  body { font-size: 10.5pt; }
  .toc, .back, .nextprev { display: none; }
  .toc + main, main { margin: 0; max-width: none; padding: 0; }
  .chapter { break-before: page; }
  .lab > h3, h4, h5 { break-after: avoid; }
  pre { white-space: pre-wrap; word-break: break-word; break-inside: avoid; }
  table { display: table; }
  a { text-decoration: none; }
}
`
