# Tuning values by feel: DebugTunables and panels

Some values can only be judged by looking: an HDR peak brightness, a spring's stiffness, a
fade's length. Rebuilding for each guess is slow, and asking an agent to "try 900" in chat
is slower. DebugTunables turns such a value into a slider the person drives while the app
runs, and an agent can build a panel of the controls that matter for what is being tested.

## In the app

Read the value through `DebugTunables` where you would have written a literal:

```swift
import DebugTrace

let peak = DebugTunables.number("hdr.peakNits", 600, range: 100...2000, step: 10)
let curve = DebugTunables.choice("hdr.toneMap", ToneMap.pq)          // String raw-value enum
let boost = DebugTunables.boolean("hdr.highlightBoost", false)
let taps = DebugTunables.integer("render.taps", 4, range: 1...16)
```

- The first read registers it; until someone moves it, it returns the default.
- Reads take a lock and look up a dictionary, which is cheap enough for every frame.
- The key's first part (`hdr`) groups it on the page, and the label comes from the last part
  (`Peak nits`). Pass `label:` to change it.
- Change the range or default in code and the next read updates the registration; a tuned
  value is clamped into the new range.
- Code that caches a derived value (a LUT, a material) reacts with
  `DebugTunables.onChange { key in … }`. A SwiftUI view that shows tuned values reads
  `DebugTunables.revision` in `body` so it redraws.
- A value that is not tuned by feel but set before a run (a test's duration, a source clip) is
  a tunable too: the page lists it, an agent sets it with `_tune`, and `onChange` tells the code
  to reload what depends on it. That is how a rarely used developer screen becomes a few
  sliders and an endpoint instead of a window.
- Values last for the run only. When one feels right, write it back as the new default.

A tunable added by a live patch (`inject`) registers the first time the patched code reads
it, so a value can become tunable without a rebuild.

Endpoints: `_tunables` lists every registered value (key, kind, label, group, value,
default, range, step, choices, `tuned`); `_tune {key, value}` sets one (clamped);
`_tune {reset: true[, key]}` restores the defaults.

## On the Apparition Store page

Debug › the app › **Panels**:
- **Tunables** shows every registered value, grouped, as sliders, toggles and menus. Moving
  one sends it to the app as it moves.
- One tab for each panel an agent saved.
- **Copy values** gives the tuned values as text to paste to an agent, which writes them back
  as the new defaults.
- **Reset all** puts every value back to its default.

## Panels an agent builds

The `apps` MCP server's `panel` tool saves a panel per bundle id in
`~/.local/state/debugtrace/panels/<bundleId>/<name>.json`. Panels survive relaunches and
rebuilds, and the page picks up an edit within a few seconds. Each control drives one of two
things:
- **A tunable:** `{kind: slider|toggle|choice, tunable: "hdr.peakNits"}`. The range, choices
  and current value come from the app.
- **An endpoint:**
  - `slider`, `toggle` or `choice` with `argument` (plus fixed `arguments`): the value is sent
    as that argument.
  - `button`: calls the endpoint.
  - `readout`: calls a query every `refreshSeconds` and shows the value at `path`, a dotted
    path into the reply's data.

Build a panel when the automatic Tunables list is too long or too unordered for the test at
hand. You can also pair the controls with a readout (frame time, measured luminance) or an
action ("replay the clip").

## Tuning on Apple Vision Pro

The page shown over the content gets in the way of judging it. There are two ways around that:
- **Another device:** open the store on a phone or iPad (over Tailscale) and tune from there
  while wearing the headset.
- **The Mac Virtual Display:** visionOS shows it in immersive environments once **Settings ›
  Developer › Allow Mac Virtual Display** is on. **Caveat:** with that setting on,
  `.progressive` immersion styles stop working. Turn it off again to test an app's
  progressive immersion, and don't tune a progressive scene through it.
