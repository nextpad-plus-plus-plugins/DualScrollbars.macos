# DualScrollbars in-app gate checklist

The plugin is band-API UI; most verification is behavioral. A probe dylib can
check the registration mechanics, the rest is AX/visual.

## Probe-checkable (NPPN_READY + delays)

1. Plugin loads; menu "Dual Scrollbars > Displays a double scrollbar" exists
   and is CHECKED after READY (host 1.1.5 path).
2. Two band registrations succeed (watch: no "[Plugins] band" errors in the
   unified log; `log stream --predicate 'eventMessage CONTAINS "band"'`).
3. Per open tab: editor width shrank by ~17pt (left) + 54pt (right); AX or a
   self-report probe can read the ScintillaView frame vs its EditorView.
4. Scroll sync editor→band: SCI_SETFIRSTVISIBLELINE on the active buffer, then
   read the DsScrollerView scroller doubleValue (needs in-process probe; or
   just visual).
5. Band→editor: programmatic [scroller setDoubleValue:] + action send, or
   visual drag; SCI_GETFIRSTVISIBLELINE must change.
6. Toggle command: invoke menu item → bands hide, editor regains full width,
   menu unchecks; invoke again → bands return.
7. Tab churn: open 3 files, close 2, split view on/off, quit — no crash, no
   console errors (band views are destroyed with their editors; the host
   tears down at shutdown BEFORE dlclose).
8. Mirrored strip interactions (visual): click a line number selects the
   line; drag extends; click marker column toggles a bookmark (chip appears
   both natively and in the strip); click a fold box on a .cpp fold header.
9. Theme flip light↔dark: strip colors and scroller rail follow
   (NPPN_DARKMODECHANGED / WORDSTYLESUPDATED refresh path).
10. Dormant path (host 1.1.4 or a build without the band API): cannot be
    tested on this machine's 1.1.5 build-release; code path = REGISTER
    returns 0 → menu item present, UNCHECKED; invoking it shows the
    "needs Nextpad++ 1.1.5" alert. Verified by code review.

## Known divergences (accepted, in README)

- Mirrored strip is drawn (STYLE_LINENUMBER colors/font, native-look glyphs),
  not a pixel copy; fixed 54pt width.
- Strip sits OUTSIDE the editor's own scroller (host band layout), Windows
  had it between text and the native scrollbar.
- Line-selection click focuses the CURRENT editor (NPPM_FOCUSEDITOR), which
  in a split view may not be the strip's own editor.
- No scroller arrows (removed from macOS); page/knob/wheel scrolling only.
