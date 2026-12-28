# Dual Scrollbars for Nextpad++ (macOS)

macOS port of [Dual Scrollbars for Notepad++](https://github.com/SaiyajinK/Dual-Scrollbars-for-Notepad-Plus-Plus)
by SaiyajinK. Ported by Andrew Letov with the author's permission.

Adds a second vertical scrollbar on the **left** of every editor, plus a
mirrored strip on the **right** showing line numbers, bookmark and
change-history markers and fold controls — navigation chrome on both edges of
a wide window.

- Both scrollbars follow the current document position (split view included).
- The mirrored strip: click a line number to select the whole line, drag to
  extend; click the marker column to toggle a bookmark; click a fold box to
  fold/unfold; scroll wheel works everywhere.
- Follows the editor theme (light/dark, line-number colors and font).
- **Plugins > Dual Scrollbars > Displays a double scrollbar** toggles it,
  like the Windows build; the plugin starts enabled and does not persist the
  toggle (upstream parity).

## Requirements

**Nextpad++ 1.1.5 or later** — the plugin is built on the editor band-view
API introduced there. On older versions it loads but stays dormant and the
menu command explains why.

## Differences from the Windows build

The Windows plugin subclasses the raw Scintilla window and pixel-mirrors the
native margins. macOS plugins have no window handles into the host, so this
port draws the mirrored strip itself (line numbers in the editor's own
line-number style, bookmark / change-history / fold marks as native-looking
glyphs) inside host-managed band views. Behavior is the same; the mirrored
strip is a redraw, not a pixel copy, and its width is fixed rather than
matching the native margins exactly.

## Building

```
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

Produces a universal (arm64 + x86_64) `DualScrollbars.dylib`, minimum macOS 11.

## License

The upstream repository carries no license file; the original author granted
permission for this macOS port and its distribution. The port's own code is
provided under the same terms as the upstream grant.
