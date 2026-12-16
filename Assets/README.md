# Brand assets

| File | Use |
|---|---|
| `halyard-lockup-{light,dark}.svg` | README header, docs, slides |
| `halyard-mark-{light,dark}.svg` | Avatar, app icon, anywhere ≥ 24 px |
| `halyard-mark-solid.svg` | Favicons, 16 px, one-ink print |
| `halyard-wordmark-*.svg` | Text-only contexts |
| `halyard-{mark,wordmark,lockup}.svg` | `currentColor` — inherits from CSS |
| `social-preview.png` | GitHub Settings → Social preview (1280×640) |
| `social-preview.svg` | Source for the above |

A mast, its boom and a filled sail, with the halyard (the line that
hoists the sail) running over the masthead and down to a cleat. The
three tones step from line (38%) to rig (68%) to sail (solid), so the eye
lands on the sail. The sail is the product: the line that raises an
on-device model to an agent that can carry real work.

**Pick the right file for the surface.** The `currentColor` variants
inherit their colour from CSS, which is what you want inside an app or a
docs site — and exactly what fails on GitHub, where README images render
as `<img>` and resolve to black on every theme. Use the explicit
`-light` / `-dark` pair with `<picture>` there.

**The graduation is the one part that does not travel.** It carries the
concept, but at 16 px the halyard line falls under a pixel and a single
ink cannot express 38% at all. `halyard-mark-solid.svg` is that fallback,
and it is a fallback rather than a replacement — prefer the graduated
mark wherever opacity survives.


## Social preview

Upload `social-preview.png` by hand at **Settings → Social preview**;
GitHub exposes no API or `gh` command for it.

Regenerate after editing the source:

```sh
rsvg-convert -w 1280 -h 640 Assets/social-preview.svg -o Assets/social-preview.png
```

**Use `rsvg-convert`, not `qlmanage`.** The macOS Quick Look renderer
pads the output to a square canvas and rescales, which silently yields a
cropped, zoomed image at the wrong aspect ratio.

The headline is set at 56px because these cards render around 500px wide
in most feeds — sized for the thumbnail rather than for the file.

**The PNG is the artifact, not a build output.** The source sets type in
the system font stack, so it renders differently on a machine without
those faces. Commit a regenerated PNG alongside any source edit rather
than assuming the SVG reproduces it.
