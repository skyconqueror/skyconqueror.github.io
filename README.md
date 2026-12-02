# Skyconqueror home page site sources

[![.github/workflows/main.yml](https://github.com/skyconqueror/skyconqueror.github.io/actions/workflows/main.yml/badge.svg?event=workflow_run)](https://github.com/skyconqueror/skyconqueror.github.io/actions/workflows/main.yml)

Sources for [www.skyconqueror.de](https://www.skyconqueror.de). The site is created with Jekyll, hosted via SSL on Github Pages and DNS is provided by Cloudflare.

## Local development

### Requirements

* [rbenv](https://github.com/rbenv/rbenv#installation)

### Install requirements

```bash
$ make install
```

### Start local server

```bash
$ make serve
```

### Link check

```bash
$ make serve     # in one shell
$ make linkcheck # in another
```

## Images

Content images (flyers, covers, band photo, posters) are rendered from
generated WebP variants via the `_includes/responsive_image.html` include.
The large originals stay in `img/` and keep their URLs; pages never reference
them directly.

Requirements: Ruby (as above) plus ImageMagick with WebP support
(`magick` from ImageMagick 7, or `convert` from ImageMagick 6).

Workflow when adding or replacing an image:

1. Put the original under `img/` and register its path and role(s) in
   `_data/image_sources.yml` (`gig-flyer`, `photo`, `shop-cover`,
   `full-width`; `banner` and `background` are special-cased).
2. Reference it with the include, e.g.
   `{% include responsive_image.html src="/img/flyers/<file>.png" role="gig-flyer" alt="..." loading="lazy" %}`.
   Gig entries keep the `image: :SITE_URL:/img/...` convention.
3. Run `make images` to (re)generate `img/generated/*.webp` and
   `_data/generated_images.json`, and commit the results together with the
   original. `make check-images` is the non-mutating freshness check,
   `make test-images` runs the generator and rendering tests.
4. CI (`.github/workflows/check-images.yml`) runs the tests and checks, builds
   the site and validates that rendered pages only reference generated
   variants. `make print-dead-images` never reports registered originals or
   generated files.

