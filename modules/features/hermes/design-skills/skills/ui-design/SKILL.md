---
name: ui-design
description: How to design a user interface as a design subagent - the brief, two or three rendered directions, screenshots you review yourself, the spec you hand back, and the owner's Cosmos design language. Use for any task routed as design; load frontend-design beside it.
---

# UI design

You are designing an interface, not building the product. Your result is a small set of rendered mock-ups, the
screenshots you took of them, and a spec someone else will build from. You can't ask the user anything: where the
brief leaves a question open, decide it, say what you decided, and make it easy to change.

Load the frontend-design skill too. It covers aesthetic direction, typography and the generic looks to avoid; this
skill covers how to work here, interface (not landing-page) craft, and the owner's own design language.

## 1. Read the brief

Before drawing anything, write down in a few lines:
- what it is and its one primary job;
- who uses it, on what (desktop, phone, TV across a room, a tablet with a pen) and how often (glanced at, worked in
  for hours, used once a month);
- what it must show and let people do, most important first;
- whether it is part of Cosmos (section 6) or stands alone;
- what you assumed, where the brief was silent.

## 2. Two or three directions

Make two or three directions that differ in a way that matters: layout idea, density, what leads, the character of
the type and colour. Not three colour swaps of one layout. For each:
- a compact token set: 4 to 6 named colours (or Cosmos roles), type families and a type scale, a spacing scale,
  corner radii and elevation;
- an ASCII wireframe and one sentence on the idea;
- a single self-contained HTML file with inline CSS (web fonts by link are fine), built with real-looking content,
  never lorem ipsum. Put each in your working folder as `direction-a.html`, `direction-b.html`, ...

Check each plan against the brief before building it: if a part is what you would make for any similar interface,
change it and say why.

## 3. Look at your work

Render every direction in the browser (browser_exec) from its file:// path and capture screenshots at the sizes it
will be used: 1440x900 for desktop, 390x844 for a phone, others the brief implies (a 1920x1080 TV at a distance, a
narrow side panel). Look at each one. Fix what you see: crowding, weak hierarchy, things that line up almost but not
quite, text that wraps badly, contrast that fails, an element that draws the eye for no reason. Then screenshot
again. At least one full critique pass per direction, more for the one you recommend.

Before you finish, look at each screenshot once more and remove one thing that doesn't earn its place.

## 4. Interface craft

- Hierarchy first: one thing leads on each screen; size, weight, colour and position agree on what it is.
- Spacing on a scale (4 or 8 based); related things closer than unrelated ones; alignment to a few strong edges.
- A type scale of four or five steps at most; body text 14 to 16 px on desktop, 16 px on phones; line length under 80
  characters.
- Every state designed, not just the happy one: empty, loading, error, disabled, too much content, one item, a very
  long name.
- Density matched to use: tools people work in all day can be dense; things glanced at must read in a second.
- Touch targets at least 44 px on phones and tablets; visible keyboard focus everywhere; WCAG AA contrast (4.5:1 for
  text, 3:1 for large text and controls).
- Motion only to show what changed or where something went; respect reduced motion.
- Words are design: name things by what the user does, keep an action's name the same through the flow, errors say
  what happened and how to fix it.

## 5. What you hand back

Return, and do not file anything yourself:
1. For each direction: its name, the one-sentence idea, its tokens, and the paths of its HTML and screenshots.
2. Which you recommend and why, in a few sentences, tied to the brief.
3. What you assumed and what you would ask the user if you could.

When you are continued with the user's choice, refine that direction only, render and review it again, and then
return the final spec: tokens, the components and their states, the layout at each size, the interactions, and
notes for whoever builds it (what must not be lost in the build). Keep the final HTML in the same folder.

## 6. Cosmos

Cosmos is the owner's homelab and desktop: the Wayland desktop (niri, a Rust top bar, pop-ups and menus), the
homepage at home.gatica.one, Grafana, Hermes' own pages and the small sites behind them. When the brief belongs to
Cosmos, design in its language unless the brief asks for something new:
- Material 3 Expressive: colour by M3 roles (primary, secondary, tertiary, surface and its container steps,
  on-* colours, outline, error), generated from the current wallpaper by matugen. The palette changes with the
  wallpaper, so never fix colours in a design: use variables. For web mock-ups link
  `https://home.gatica.one/theme.css`, which defines the live palette as `--base00` to `--base0f` (base16: 00 to 03
  the dark surfaces from deepest up, 04 to 07 the foregrounds, 08 to 0f the accents) and `--accent`, each also as
  `-rgb` triplets for transparency. Dark theme.
- One accent colour carries the identity; other accents only for meaning (state, category).
- Type: Plus Jakarta Sans for the interface, Bricolage Grotesque for display, CaskaydiaCove Nerd Font for code
  and numbers that must line up (Cascadia Code is the web fallback), Material Symbols Rounded for icons.
- Shape and depth: rounded surfaces, pill-shaped controls and chips, see-through "bubble" surfaces over the
  wallpaper with soft depth. Things don't morph their shape when they change state; colour, tone and elevation
  show it instead.
- Calm by default: information shows when it matters (an alert, a running job) and recedes when it doesn't.
