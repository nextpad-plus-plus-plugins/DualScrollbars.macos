// DualScrollbarsPlugin.mm — "Dual Scrollbars" for Nextpad++, macOS.
// Original Windows plugin by SaiyajinK
// (https://github.com/SaiyajinK/Dual-Scrollbars-for-Notepad-Plus-Plus).
// macOS port by Andrew Letov, with the author's permission.
//
// Adds a second vertical scrollbar on the LEFT of every editor, plus a
// mirrored strip on the RIGHT showing line numbers, bookmark / change-history
// markers and fold controls — so both edges of a wide window carry the
// navigation chrome. Both scrollbars follow the document; clicks on the
// mirrored strip select lines, toggle bookmarks and folds.
//
// Port design (no Windows window-surgery here):
//   * The Windows build subclasses the raw Scintilla HWND, carves its layout
//     with SetWindowPos and pixel-mirrors the native margins with StretchBlt.
//     On macOS plugins have no view handle into the host, so the port uses
//     the host 1.1.5 editor band-view API (NPPM_BANDVIEW_*): one band at
//     NPPBAND_EDGE_LEFT (the second scrollbar) and one at NPPBAND_EDGE_RIGHT
//     (the mirrored margins, drawn — not pixel-copied — with the editor's own
//     STYLE_LINENUMBER colors and font metrics).
//   * All document state is queried through buffer-targeted SCI sends (the
//     band's bufferID is a valid send handle on 1.1.5), so each strip tracks
//     ITS OWN buffer, split views included.
//   * Scroll position sync is event-driven (SCN_UPDATEUI / SCN_MODIFIED /
//     NPPN_BUFFERACTIVATED); a slow 300 ms timer picks up what has no
//     notification (zoom, margin reconfiguration, style changes) — the
//     Windows build polls everything at 40 ms instead.
//   * Gating: NPPM_BANDVIEW_REGISTER returns 0 on hosts older than 1.1.5;
//     the plugin then stays dormant and the menu command explains itself.
//   * Parity kept: enabled by default, no persistence (upstream has no ini),
//     single toggle menu command with a checkmark.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>

static const char *PLUGIN_NAME = "Dual Scrollbars";
static const char *MODULE_NAME = "DualScrollbars";

static NppData  g_npp;
static FuncItem g_func[1];

static intptr_t g_leftHandle  = 0;   // scroller band (NPPBAND_EDGE_LEFT)
static intptr_t g_rightHandle = 0;   // mirrored margins band (NPPBAND_EDGE_RIGHT)
static bool     g_bandApi     = false;
static bool     g_enabled     = true;    // upstream default: on, not persisted
static int      g_bookmarkId  = 20;
static NSMutableSet<NSView *> *g_views  = nil;  // live band views (both kinds)
static NSTimer *g_timer = nil;

// --- host helpers -------------------------------------------------------------

static intptr_t nppSend(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage ? g_npp._sendMessage(g_npp._nppHandle, msg, w, l) : 0;
}

// Buffer-targeted SCI send: handle = the band's bufferID (host 1.1.5+).
static intptr_t sciB(void *bufId, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return (bufId && g_npp._sendMessage)
        ? g_npp._sendMessage((uintptr_t)bufId, msg, w, l) : 0;
}

static NSColor *colorFromSci(intptr_t bgr) {
    return [NSColor colorWithSRGBRed:((bgr      ) & 0xFF) / 255.0
                               green:((bgr >>  8) & 0xFF) / 255.0
                                blue:((bgr >> 16) & 0xFF) / 255.0
                               alpha:1.0];
}

// --- shared per-buffer metrics -------------------------------------------------

struct DsMetrics {
    intptr_t firstVisible = 0;    // display lines
    intptr_t displayTotal = 1;    // display lines in the whole document
    intptr_t linesOnScreen = 1;
    intptr_t lineCount = 1;       // document lines
    CGFloat  lineHeight = 16.0;
    intptr_t fore = 0, back = 0xFFFFFF;
    int      sizeHundredths = 1000;  // STYLE_LINENUMBER fractional size + zoom
};

static DsMetrics dsReadMetrics(void *bufId) {
    DsMetrics m;
    m.firstVisible  = sciB(bufId, SCI_GETFIRSTVISIBLELINE);
    m.lineCount     = std::max<intptr_t>(1, sciB(bufId, SCI_GETLINECOUNT));
    // docLine >= lineCount returns the total display-line count (wrap + folds).
    m.displayTotal  = std::max<intptr_t>(1, sciB(bufId, SCI_VISIBLEFROMDOCLINE,
                                                 (uintptr_t)m.lineCount));
    m.linesOnScreen = std::max<intptr_t>(1, sciB(bufId, SCI_LINESONSCREEN));
    m.lineHeight    = std::max<CGFloat>(1.0, (CGFloat)sciB(bufId, SCI_TEXTHEIGHT, 0));
    m.fore          = sciB(bufId, SCI_STYLEGETFORE, STYLE_LINENUMBER);
    m.back          = sciB(bufId, SCI_STYLEGETBACK, STYLE_LINENUMBER);
    int frac = (int)sciB(bufId, SCI_STYLEGETSIZEFRACTIONAL, STYLE_LINENUMBER);
    if (frac <= 0) frac = (int)sciB(bufId, SCI_STYLEGETSIZE, STYLE_LINENUMBER) * 100;
    if (frac <= 0) frac = 1000;
    m.sizeHundredths = std::max(100, frac + (int)sciB(bufId, SCI_GETZOOM) * 100);
    return m;
}

static NSColor *dsSeparatorColor(intptr_t back) {
    // Darken a light margin background / lighten a dark one, like the gray
    // non-client border the Windows build samples.
    double r = ((back      ) & 0xFF) / 255.0;
    double g = ((back >>  8) & 0xFF) / 255.0;
    double b = ((back >> 16) & 0xFF) / 255.0;
    double lum = 0.299 * r + 0.587 * g + 0.114 * b;
    return lum > 0.5 ? [NSColor colorWithSRGBRed:r * 0.72 green:g * 0.72 blue:b * 0.72 alpha:1]
                     : [NSColor colorWithSRGBRed:r + (1 - r) * 0.28
                                           green:g + (1 - g) * 0.28
                                            blue:b + (1 - b) * 0.28 alpha:1];
}

// Wheel → line scroll, with Windows-style remainder accumulation.
static void dsWheel(void *bufId, NSEvent *event, double *accum, CGFloat lineHeight) {
    double deltaPixels;
    if (event.hasPreciseScrollingDeltas)
        deltaPixels = event.scrollingDeltaY;
    else
        deltaPixels = event.scrollingDeltaY * lineHeight;
    *accum += deltaPixels;
    intptr_t lines = (intptr_t)(*accum / std::max<CGFloat>(1.0, lineHeight));
    if (lines == 0) return;
    *accum -= (double)lines * lineHeight;
    // Positive wheel delta scrolls up → negative line scroll.
    sciB(bufId, SCI_LINESCROLL, 0, -lines);
}

// --- DsScrollerView: the second (left) scrollbar -------------------------------

@interface DsScrollerView : NSView
@property(nonatomic) void *bufId;
@property(nonatomic, strong) NSScroller *scroller;
@property(nonatomic) BOOL syncing;
@property(nonatomic) double wheelAccum;
@property(nonatomic) CGFloat cachedLineHeight;
@property(nonatomic, strong) NSColor *backColor;
@property(nonatomic, strong) NSColor *sepColor;
- (void)dsRefresh:(BOOL)force;
@end

@implementation DsScrollerView

- (instancetype)initWithBufferId:(void *)bufId {
    self = [super initWithFrame:NSMakeRect(0, 0, 17, 100)];
    if (!self) return nil;
    _bufId = bufId;
    _cachedLineHeight = 16.0;
    _backColor = [NSColor windowBackgroundColor];
    _sepColor  = [NSColor separatorColor];
    _scroller = [[NSScroller alloc] initWithFrame:NSMakeRect(0, 0, 16, 100)];
    _scroller.scrollerStyle = NSScrollerStyleLegacy;
    _scroller.enabled = YES;
    _scroller.target = self;
    _scroller.action = @selector(dsScrolled:);
    [self addSubview:_scroller];
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    [super resizeSubviewsWithOldSize:oldSize];
    [self dsLayout];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self dsLayout];
}

- (void)dsLayout {
    NSRect b = self.bounds;
    // 1 pt separator on the right edge (between this rail and the editor).
    _scroller.frame = NSMakeRect(0, 0, std::max<CGFloat>(1.0, b.size.width - 1.0),
                                 b.size.height);
}

- (void)drawRect:(NSRect)dirty {
    [_backColor setFill];
    NSRectFill(self.bounds);
    [_sepColor setFill];
    NSRectFill(NSMakeRect(NSMaxX(self.bounds) - 1.0, 0, 1.0, self.bounds.size.height));
}

- (void)dsRefresh:(BOOL)force {
    if (_syncing) return;
    DsMetrics m = dsReadMetrics(_bufId);
    _cachedLineHeight = m.lineHeight;
    intptr_t maxFirst = std::max<intptr_t>(0, m.displayTotal - m.linesOnScreen);
    double value = maxFirst > 0 ? (double)m.firstVisible / (double)maxFirst : 0.0;
    double prop  = std::min(1.0, (double)m.linesOnScreen / (double)m.displayTotal);
    _syncing = YES;
    if (force || fabs(_scroller.doubleValue - value) > 1e-9 ||
        fabs(_scroller.knobProportion - prop) > 1e-9) {
        _scroller.doubleValue = value;
        _scroller.knobProportion = prop;
        _scroller.enabled = (maxFirst > 0);
        [_scroller setNeedsDisplay:YES];
    }
    _syncing = NO;
    if (force) {
        NSColor *back = colorFromSci(m.back);
        if (![back isEqual:_backColor]) {
            _backColor = back;
            _sepColor  = dsSeparatorColor(m.back);
            [self setNeedsDisplay:YES];
        }
    }
}

- (void)dsScrolled:(NSScroller *)sender {
    if (_syncing) return;
    DsMetrics m = dsReadMetrics(_bufId);
    intptr_t maxFirst = std::max<intptr_t>(0, m.displayTotal - m.linesOnScreen);
    intptr_t target = m.firstVisible;
    switch (sender.hitPart) {
        case NSScrollerKnob:
        case NSScrollerKnobSlot:
            target = (intptr_t)llround(sender.doubleValue * (double)maxFirst);
            break;
        case NSScrollerDecrementPage: target = m.firstVisible - m.linesOnScreen; break;
        case NSScrollerIncrementPage: target = m.firstVisible + m.linesOnScreen; break;
        default: return;   // scroller arrows no longer exist on macOS
    }
    target = std::clamp<intptr_t>(target, 0, maxFirst);
    if (target != m.firstVisible)
        sciB(_bufId, SCI_SETFIRSTVISIBLELINE, (uintptr_t)target);
    [self dsRefresh:NO];
}

- (void)scrollWheel:(NSEvent *)event {
    double accum = _wheelAccum;
    dsWheel(_bufId, event, &accum, _cachedLineHeight);
    _wheelAccum = accum;
    [self dsRefresh:NO];
}

@end

// --- DsMirrorView: mirrored margins on the right --------------------------------
//
// Column layout, left → right (the horizontal mirror of the native margins,
// like the Windows StretchBlt flip): [fold][markers][line numbers].

@interface DsMirrorView : NSView
@property(nonatomic) void *bufId;
@property(nonatomic) double wheelAccum;
@property(nonatomic) intptr_t dragAnchorLine;   // -1 when not dragging
@property(nonatomic) uint64_t lastSignature;
@property(nonatomic) DsMetrics metrics;
- (void)dsRefresh:(BOOL)force;
@end

static const CGFloat kDsFoldW   = 9.0;
static const CGFloat kDsMarkW   = 11.0;
static const CGFloat kDsMirrorThickness = 54.0;

@implementation DsMirrorView

- (instancetype)initWithBufferId:(void *)bufId {
    self = [super initWithFrame:NSMakeRect(0, 0, kDsMirrorThickness, 100)];
    if (!self) return nil;
    _bufId = bufId;
    _dragAnchorLine = -1;
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)dsRefresh:(BOOL)force {
    DsMetrics m = dsReadMetrics(_bufId);
    _metrics = m;
    // Cheap change signature: anything the painted content depends on that is
    // cheap to read. Marker/fold changes arrive via SCN_MODIFIED → force.
    uint64_t sig = 1469598103934665603ULL;
    auto mix = [&sig](uint64_t v) { sig ^= v + 1; sig *= 1099511628211ULL; };
    mix((uint64_t)m.firstVisible); mix((uint64_t)m.lineCount);
    mix((uint64_t)m.displayTotal); mix((uint64_t)(m.lineHeight * 4));
    mix((uint64_t)m.fore); mix((uint64_t)m.back); mix((uint64_t)m.sizeHundredths);
    if (force || sig != _lastSignature) {
        _lastSignature = sig;
        [self setNeedsDisplay:YES];
    }
}

- (intptr_t)docLineAtY:(CGFloat)y {
    const DsMetrics &m = _metrics;
    intptr_t displayLine = m.firstVisible
        + (intptr_t)(std::max<CGFloat>(0, y) / std::max<CGFloat>(1, m.lineHeight));
    intptr_t docLine = sciB(_bufId, SCI_DOCLINEFROMVISIBLE, (uintptr_t)displayLine);
    return (docLine >= 0 && docLine < m.lineCount) ? docLine : -1;
}

- (void)drawRect:(NSRect)dirty {
    const DsMetrics m = dsReadMetrics(_bufId);
    _metrics = m;
    NSRect b = self.bounds;

    NSColor *back = colorFromSci(m.back);
    NSColor *fore = colorFromSci(m.fore);
    [back setFill];
    NSRectFill(b);
    [dsSeparatorColor(m.back) setFill];
    NSRectFill(NSMakeRect(0, 0, 1.0, b.size.height));   // left edge separator

    CGFloat fontSize = std::max(6.0, m.sizeHundredths / 100.0);
    NSFont *font = nil;
    char faceName[128] = {};
    sciB(_bufId, SCI_STYLEGETFONT, STYLE_LINENUMBER, (intptr_t)faceName);
    if (faceName[0])
        font = [NSFont fontWithName:@(faceName) size:fontSize];
    if (!font)
        font = [NSFont monospacedDigitSystemFontOfSize:fontSize weight:NSFontWeightRegular];
    NSDictionary *attrs = @{ NSFontAttributeName: font,
                             NSForegroundColorAttributeName: fore };

    const CGFloat lineH = m.lineHeight;
    const intptr_t rows = (intptr_t)(b.size.height / lineH) + 2;
    const uint32_t bookmarkBit = (g_bookmarkId >= 0 && g_bookmarkId < 32)
        ? (1u << g_bookmarkId) : 0;

    static NSColor *histModified, *histSaved, *histRevOrigin, *histRevModified, *bookmarkColor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        histModified    = [NSColor colorWithSRGBRed:0.91 green:0.64 blue:0.24 alpha:1]; // amber
        histSaved       = [NSColor colorWithSRGBRed:0.18 green:0.65 blue:0.45 alpha:1]; // green
        histRevOrigin   = [NSColor colorWithSRGBRed:0.55 green:0.55 blue:0.55 alpha:1]; // gray
        histRevModified = [NSColor colorWithSRGBRed:0.85 green:0.47 blue:0.15 alpha:1]; // orange
        bookmarkColor   = [NSColor colorWithSRGBRed:0.56 green:0.35 blue:0.80 alpha:1]; // violet
    });

    for (intptr_t row = 0; row < rows; row++) {
        intptr_t displayLine = m.firstVisible + row;
        intptr_t docLine = sciB(_bufId, SCI_DOCLINEFROMVISIBLE, (uintptr_t)displayLine);
        if (docLine < 0 || docLine >= m.lineCount) continue;
        // Continuation rows of wrapped/annotated lines carry no margin content.
        if (sciB(_bufId, SCI_VISIBLEFROMDOCLINE, (uintptr_t)docLine) != displayLine)
            continue;

        const CGFloat y = row * lineH;

        // Fold column.
        intptr_t level = sciB(_bufId, SCI_GETFOLDLEVEL, (uintptr_t)docLine);
        if (level & SC_FOLDLEVELHEADERFLAG) {
            BOOL expanded = sciB(_bufId, SCI_GETFOLDEXPANDED, (uintptr_t)docLine) != 0;
            NSRect box = NSMakeRect(2.0, y + lineH / 2 - 3.5, 7.0, 7.0);
            NSBezierPath *p = [NSBezierPath bezierPathWithRect:box];
            [fore setStroke];
            p.lineWidth = 1.0;
            [p stroke];
            [fore setFill];
            NSRectFill(NSMakeRect(box.origin.x + 1.5, y + lineH / 2 - 0.5, 4.0, 1.0));
            if (!expanded)
                NSRectFill(NSMakeRect(box.origin.x + 3.0, box.origin.y + 1.5, 1.0, 4.0));
        }

        // Marker column: bookmark chip + change-history bar.
        uint32_t markers = (uint32_t)sciB(_bufId, SCI_MARKERGET, (uintptr_t)docLine);
        if (bookmarkBit && (markers & bookmarkBit)) {
            NSRect chip = NSMakeRect(kDsFoldW + 2.0, y + lineH / 2 - 3.5, 7.0, 7.0);
            [bookmarkColor setFill];
            [[NSBezierPath bezierPathWithOvalInRect:chip] fill];
        }
        NSColor *hist = nil;
        if      (markers & (1u << SC_MARKNUM_HISTORY_MODIFIED))             hist = histModified;
        else if (markers & (1u << SC_MARKNUM_HISTORY_SAVED))                hist = histSaved;
        else if (markers & (1u << SC_MARKNUM_HISTORY_REVERTED_TO_MODIFIED)) hist = histRevModified;
        else if (markers & (1u << SC_MARKNUM_HISTORY_REVERTED_TO_ORIGIN))   hist = histRevOrigin;
        if (hist) {
            [hist setFill];
            NSRectFill(NSMakeRect(kDsFoldW + kDsMarkW - 3.0, y, 3.0, lineH));
        }

        // Line number, right-aligned.
        char num[24];
        snprintf(num, sizeof(num), "%lld", (long long)(docLine + 1));
        NSString *s = @(num);
        NSSize sz = [s sizeWithAttributes:attrs];
        CGFloat x = b.size.width - 3.0 - sz.width;
        [s drawAtPoint:NSMakePoint(std::max(kDsFoldW + kDsMarkW, x),
                                   y + (lineH - sz.height) / 2.0)
        withAttributes:attrs];
    }
}

// --- interactions ---------------------------------------------------------------

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    intptr_t docLine = [self docLineAtY:p.y];
    if (docLine < 0) return;

    if (p.x < kDsFoldW) {
        intptr_t level = sciB(_bufId, SCI_GETFOLDLEVEL, (uintptr_t)docLine);
        if (level & SC_FOLDLEVELHEADERFLAG) {
            sciB(_bufId, SCI_TOGGLEFOLD, (uintptr_t)docLine);
            [self dsRefresh:YES];
        }
        return;
    }
    if (p.x < kDsFoldW + kDsMarkW) {
        if (g_bookmarkId >= 0 && g_bookmarkId < 32) {
            uint32_t markers = (uint32_t)sciB(_bufId, SCI_MARKERGET, (uintptr_t)docLine);
            if (markers & (1u << g_bookmarkId))
                sciB(_bufId, SCI_MARKERDELETE, (uintptr_t)docLine, g_bookmarkId);
            else
                sciB(_bufId, SCI_MARKERADD, (uintptr_t)docLine, g_bookmarkId);
            [self setNeedsDisplay:YES];
        }
        return;
    }
    // Number area: whole-line selection, drag extends (Windows parity).
    _dragAnchorLine = docLine;
    [self selectFromLine:docLine toLine:docLine];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragAnchorLine < 0) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    intptr_t docLine = [self docLineAtY:p.y];
    if (docLine >= 0)
        [self selectFromLine:_dragAnchorLine toLine:docLine];
}

- (void)mouseUp:(NSEvent *)event {
    _dragAnchorLine = -1;
}

- (void)selectFromLine:(intptr_t)anchorLine toLine:(intptr_t)currentLine {
    const DsMetrics &m = _metrics;
    anchorLine  = std::clamp<intptr_t>(anchorLine, 0, m.lineCount - 1);
    currentLine = std::clamp<intptr_t>(currentLine, 0, m.lineCount - 1);
    intptr_t firstLine = std::min(anchorLine, currentLine);
    intptr_t lastLine  = std::max(anchorLine, currentLine);
    intptr_t start = sciB(_bufId, SCI_POSITIONFROMLINE, (uintptr_t)firstLine);
    intptr_t end = (lastLine + 1 < m.lineCount)
        ? sciB(_bufId, SCI_POSITIONFROMLINE, (uintptr_t)(lastLine + 1))
        : sciB(_bufId, SCI_GETLINEENDPOSITION, (uintptr_t)lastLine);
    sciB(_bufId, SCI_SETSEL, (uintptr_t)start, end);
    sciB(_bufId, SCI_SCROLLCARET);
    nppSend(NPPM_FOCUSEDITOR);
}

- (void)scrollWheel:(NSEvent *)event {
    double accum = _wheelAccum;
    dsWheel(_bufId, event, &accum, _metrics.lineHeight);
    _wheelAccum = accum;
    [self dsRefresh:NO];
}

@end

// --- refresh plumbing ------------------------------------------------------------

static bool dsViewIsOnScreen(NSView *v) {
    return v.window != nil && !v.isHiddenOrHasHiddenAncestor;
}

static void dsRefreshViews(bool force, bool visibleOnly) {
    if (!g_views) return;
    for (NSView *v in [g_views copy]) {
        if (visibleOnly && !dsViewIsOnScreen(v)) continue;
        if ([v isKindOfClass:[DsScrollerView class]])
            [(DsScrollerView *)v dsRefresh:force];
        else if ([v isKindOfClass:[DsMirrorView class]])
            [(DsMirrorView *)v dsRefresh:force];
    }
}

// --- band factories (NO host calls inside — documented contract) ------------------

static void *dsCreateScrollerView(void *bufferID, void *) {
    DsScrollerView *v = [[DsScrollerView alloc] initWithBufferId:bufferID];
    if (!g_views) g_views = [NSMutableSet set];
    [g_views addObject:v];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([g_views containsObject:v]) [v dsRefresh:YES];
    });
    return (__bridge_retained void *)v;
}

static void *dsCreateMirrorView(void *bufferID, void *) {
    DsMirrorView *v = [[DsMirrorView alloc] initWithBufferId:bufferID];
    if (!g_views) g_views = [NSMutableSet set];
    [g_views addObject:v];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([g_views containsObject:v]) [v dsRefresh:YES];
    });
    return (__bridge_retained void *)v;
}

static void dsWillDestroyView(void *, void *view, void *) {
    NSView *v = (__bridge NSView *)view;
    [g_views removeObject:v];
}

// --- enable / disable / toggle -----------------------------------------------------

static void dsUpdateMenuCheck() {
    if (g_func[0]._cmdID)
        nppSend(NPPM_SETMENUITEMCHECK, (uintptr_t)g_func[0]._cmdID, g_enabled ? 1 : 0);
}

static void dsRegisterBands() {
    g_bookmarkId = (int)nppSend(NPPM_GETBOOKMARKID);
    if (g_bookmarkId < 0 || g_bookmarkId >= 32) g_bookmarkId = 20;

    CGFloat scrollerW = [NSScroller scrollerWidthForControlSize:NSControlSizeRegular
                                                  scrollerStyle:NSScrollerStyleLegacy];
    NppBandViewReg left = {};
    left.moduleName = MODULE_NAME;
    left.edge       = NPPBAND_EDGE_LEFT;
    left.thickness  = (int32_t)llround(scrollerW + 1.0);
    left.createView = dsCreateScrollerView;
    left.willDestroyView = dsWillDestroyView;
    g_leftHandle = nppSend(NPPM_BANDVIEW_REGISTER, sizeof(NppBandViewReg), (intptr_t)&left);
    if (!g_leftHandle) { g_bandApi = false; return; }

    NppBandViewReg right = {};
    right.moduleName = MODULE_NAME;
    right.edge       = NPPBAND_EDGE_RIGHT;
    right.thickness  = (int32_t)kDsMirrorThickness;
    right.createView = dsCreateMirrorView;
    right.willDestroyView = dsWillDestroyView;
    g_rightHandle = nppSend(NPPM_BANDVIEW_REGISTER, sizeof(NppBandViewReg), (intptr_t)&right);

    g_bandApi = true;
}

static void dsStartTimer() {
    if (g_timer) return;
    g_timer = [NSTimer timerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *) {
        if (g_enabled) dsRefreshViews(false, true);
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_timer forMode:NSRunLoopCommonModes];
}

static void dsStopTimer() {
    [g_timer invalidate];
    g_timer = nil;
}

static void dsToggle() {
    if (!g_bandApi) {
        g_enabled = false;
        dsUpdateMenuCheck();
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Dual Scrollbars";
        alert.informativeText = @"This plugin needs Nextpad++ 1.1.5 or later "
                                @"(the editor band-view API). Please update Nextpad++.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    g_enabled = !g_enabled;
    nppSend(NPPM_BANDVIEW_SETVISIBLE, (uintptr_t)g_leftHandle,  g_enabled ? 1 : 0);
    if (g_rightHandle)
        nppSend(NPPM_BANDVIEW_SETVISIBLE, (uintptr_t)g_rightHandle, g_enabled ? 1 : 0);
    dsUpdateMenuCheck();
    if (g_enabled) dsRefreshViews(true, false);
}

// --- exports -------------------------------------------------------------------------

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) {
    g_npp = data;
}

NPP_EXPORT const char *getName(void) {
    return PLUGIN_NAME;
}

NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    snprintf(g_func[0]._itemName, sizeof(g_func[0]._itemName), "%s",
             "Displays a double scrollbar");
    g_func[0]._pFunc = dsToggle;
    g_func[0]._init2Check = true;    // upstream default: enabled
    g_func[0]._pShKey = nullptr;
    *nbF = 1;
    return g_func;
}

NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
    case NPPN_READY:
        dsRegisterBands();
        if (g_bandApi) {
            dsStartTimer();
            dsUpdateMenuCheck();
        } else {
            g_enabled = false;
            dsUpdateMenuCheck();
        }
        break;
    case NPPN_BUFFERACTIVATED:
        if (g_enabled) dsRefreshViews(false, true);
        break;
    case NPPN_DARKMODECHANGED:
    case NPPN_WORDSTYLESUPDATED:
        if (g_enabled) dsRefreshViews(true, false);
        break;
    case SCN_UPDATEUI:
    case SCN_MODIFIED:
        if (g_enabled) dsRefreshViews(false, true);
        break;
    case NPPN_SHUTDOWN:
        dsStopTimer();
        if (g_leftHandle)  { nppSend(NPPM_BANDVIEW_UNREGISTER, (uintptr_t)g_leftHandle);  g_leftHandle = 0; }
        if (g_rightHandle) { nppSend(NPPM_BANDVIEW_UNREGISTER, (uintptr_t)g_rightHandle); g_rightHandle = 0; }
        break;
    default:
        break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

} // extern "C"
