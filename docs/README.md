# The owner's manual

The source of the Picture Rail owner's manual, published at
<https://bbangert.github.io/picture_rail/>. It is a static site built with
[Astro Starlight](https://starlight.astro.build/). This file is for people
editing the manual and is not part of the site.

Nothing in this folder goes into the firmware: the firmware build and the
source bundle never read `docs/`.

## Preview it

Node is pinned in `mise.toml` in this folder (the firmware toolchain in the
repository's own `mise.toml` has no Node).

```sh
cd docs
mise install
npm ci
npm run dev        # live preview at http://localhost:4321/picture_rail/
npm run build      # the real build, into dist/; fails on a broken link
npm run preview    # serves dist/ as GitHub Pages will
```

`.npmrc` keeps packages' install scripts from running; the site builds
without them. Versions in `package.json` are exact, and
`package-lock.json` is committed. `npm audit` reports advisories against
the SVG and HTML parsers Astro bundles. They are about untrusted input,
and the build only ever reads the files in this folder.

## Where things are

| Path | What |
| --- | --- |
| `src/content/docs/` | The pages, one file each, in a folder per sidebar group |
| `src/assets/diagrams/` | The diagrams, as SVG files |
| `src/styles/manual.css` | The look: colours, type, spacing |
| `src/components/` | The cards on the welcome page |
| `astro.config.mjs` | Site address, sidebar order, plugins |

A new page has to be added to the sidebar in `astro.config.mjs`, in
reading order.

## Writing rules

The manual is for people who own a frame, not for developers.

1. **Nothing for developers.** No code blocks, no setting keys
   (`interval_ms`), no file names, no SSH, no module names, no links to the
   repository.
2. **Simple.** Short pages, numbered steps, one idea per section. When in
   doubt, cut.
3. **Works on every device.** Check a page at phone width. Never disable
   zoom.
4. **It describes the newest stable release**, not unreleased work.
5. **One manual for both frames**, written around how the frame is
   standing (landscape or portrait). Where something exists on one model
   only, say so in a short note, naming the model as "the 10-inch frame"
   or "the 15.6-inch frame".

Name a setting by the label the frame shows, in bold or as a heading:
`**Photo interval**`. The frame writes its labels in capitals; the manual
writes them as they are declared in the code, which is how the settings
page on a phone shows them. Buttons are written as the frame shows them
(**SAVE**, **DISCARD**).

`test/picture_rail/manual_test.exs` checks this on every pull request:
each setting the frame shows must be named on the page for its section,
and no page may hold a code block or a setting key. Renaming a setting in
the code fails that test until the manual follows, so change both in the
same pull request.

## Links and pictures

The site lives under `/picture_rail/`, and the build fails on any link it
can't follow. There is one way to write a link to another page:

```md
[Slideshow](/picture_rail/settings/slideshow/)
[Fade](/picture_rail/settings/slideshow/#fade)
```

Start with `/picture_rail/` and end the page's address with `/`. A relative
link (`../settings/slideshow/`), a link without the first part, and one
without the last `/` are all refused. A heading's address is its text in
lower case with hyphens.

A picture is referred to by its path from the page, and gets its final
address by itself:

```md
![What the picture shows, in a sentence.](../../../assets/diagrams/tap-zones.svg)
```

The text in the square brackets is read out by screen readers. A picture
opens large when tapped. To leave one out of that, write it as
`<img data-zoom-off>`.

Notes work in `.md` and `.mdx` alike:

```md
:::note
Only on the 10-inch frame.
:::
```

Use `.mdx` only when a page needs a component, such as `<Steps>`. Leave
`markdown.headingLinks` on in `astro.config.mjs`: with it off, the link
check no longer finds headings. The link symbol it would show beside each
heading is hidden in `manual.css`.

## Diagrams

Diagrams are drawn by hand as SVG files, one per file, and follow
`tap-zones.svg`:

- Their own colours, with no part left clear, so a diagram looks the same
  on the light and the dark page. A diagram of the frame is dark, like its
  screen, and uses the panel's colours (`lib/picture_rail/view/theme.ex`).
- A `<title>` and a `<desc>`.
- An 800-unit-wide drawing, with no text smaller than 30 units, so it can
  be read on a phone before it is enlarged.
- Text in the system font stack. A picture can't load a font, so Antonio
  is not available inside one.

Screenshots and video can be added the same way later: a PNG beside the
diagrams is referred to like an SVG, and gets the same tap-to-enlarge.

## Publishing

`.github/workflows/docs.yml` builds and publishes the site.

- A **pull request** that touches `docs/` is built and its links checked.
  Nothing is published.
- A **stable release** publishes the manual from that release's tag, so
  the site always matches what frames run. Pre-releases don't publish.
- **Run by hand** (Actions > Manual > Run workflow) to publish a fix
  between releases. Leave the ref empty for the newest stable release, or
  give a branch, tag or commit. Before publishing `main`, check that it
  doesn't describe behaviour no release has yet.
