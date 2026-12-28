// DsProbe - in-app validation probe for DualScrollbars.macos. NOT part of the plugin.
//
// Installed as plugins/DsProbe/DsProbe.dylib next to the plugin, it drives the
// real app from NPPN_READY and writes [PASS]/[FAIL] lines plus a final
// "RESULT: ..." to /tmp/claude-502/ds-probe/ds-probe.log, then touches
// /tmp/claude-502/ds-probe/ds-probe-done.
//
// Driver pattern (host bead nppmac-c3e.19): a REPEATING NSTimer pump with a
// due-time ledger; waits across tab churn are pure waits.
//
// Compile (from the repo root):
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src -I ../../notepad-plus-plus-macos/scintilla/include \
//     -framework Cocoa -o probe/DsProbe.dylib probe/DsProbe.mm

#import <Cocoa/Cocoa.h>

#include <sys/stat.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#define IDM_FILE_CLOSE 41003

static NppData g_npp;
static FuncItem g_item[1];
static FILE* g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer* g_pump = nil;
static int g_pendingStep = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;

static int g_scrollersBeforeClose = 0;
static intptr_t g_firstBeforeDrag = -1;

static const char* kDir = "/tmp/claude-502/ds-probe";
static NSString* const kFixturePath = @"/tmp/claude-502/ds-probe/fixture.txt";

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
	return g_npp._sendMessage(g_npp._nppHandle, msg, w, l);
}
static uintptr_t sciHandle() {
	int view = 0;
	npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
	return view == 1 ? g_npp._scintillaSecondHandle : g_npp._scintillaMainHandle;
}
static intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
	return g_npp._sendMessage(sciHandle(), msg, w, l);
}

static void logLine(const char* fmt, ...) {
	if (!g_log) return;
	va_list args;
	va_start(args, fmt);
	vfprintf(g_log, fmt, args);
	va_end(args);
	fputc('\n', g_log);
	fflush(g_log);
}

static void check(bool ok, const char* what) {
	(ok ? g_pass : g_fail)++;
	logLine("[%s] %s", ok ? "PASS" : "FAIL", what);
}

static void next(int step, double delaySeconds) {
	g_pendingStep = step;
	g_due = CFAbsoluteTimeGetCurrent() + delaySeconds;
}

static void finish() {
	logLine("RESULT: %s (%d pass, %d fail)", g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
	if (g_log) fclose(g_log);
	g_log = nullptr;
	char done[256];
	snprintf(done, sizeof(done), "%s/ds-probe-done", kDir);
	FILE* marker = fopen(done, "w");
	if (marker) fclose(marker);
	[g_pump invalidate];
	g_pump = nil;
}

static NSArray<NSView*>* viewsOfClass(NSString* className) {
	Class cls = NSClassFromString(className);
	NSMutableArray<NSView*>* found = [NSMutableArray array];
	if (!cls) return found;
	for (NSWindow* window in [NSApp windows]) {
		if (!window.contentView) continue;
		NSMutableArray<NSView*>* queue = [NSMutableArray arrayWithObject:window.contentView];
		while (queue.count) {
			NSView* view = queue.firstObject;
			[queue removeObjectAtIndex:0];
			if ([view isKindOfClass:cls]) [found addObject:view];
			[queue addObjectsFromArray:view.subviews];
		}
	}
	return found;
}

static int onScreenCount(NSArray<NSView*>* views) {
	int count = 0;
	for (NSView* view in views) {
		if (view.window && !view.isHiddenOrHasHiddenAncestor)
			++count;
	}
	return count;
}

static NSView* frontmostOnScreen(NSArray<NSView*>* views) {
	for (NSView* view in views) {
		if (view.window && !view.isHiddenOrHasHiddenAncestor)
			return view;
	}
	return nil;
}

static bool invokePluginCommand(const char* pluginName, const char* itemTitle) {
	NSMenu* mainMenu = [NSApp mainMenu];
	for (NSMenuItem* top in mainMenu.itemArray) {
		if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
		for (NSMenuItem* pluginItem in top.submenu.itemArray) {
			if (![pluginItem.title isEqualToString:@(pluginName)]) continue;
			NSMenu* submenu = pluginItem.submenu;
			for (NSInteger i = 0; i < (NSInteger)submenu.itemArray.count; ++i) {
				if ([submenu.itemArray[(NSUInteger)i].title isEqualToString:@(itemTitle)]) {
					[submenu performActionForItemAtIndex:i];
					return true;
				}
			}
		}
	}
	return false;
}

static void step(int index);

static void pump() {
	if (g_inPump) return;
	g_inPump = true;
	if (g_pendingStep >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
		const int index = g_pendingStep;
		g_pendingStep = -1;
		step(index);
	}
	g_inPump = false;
}

static void step(int index) {
	switch (index) {
	case 1: {   // bands installed per editor
		NSArray* scrollers = viewsOfClass(@"DsScrollerView");
		NSArray* mirrors = viewsOfClass(@"DsMirrorView");
		check(scrollers.count >= 1, "DsScrollerView installed (left band)");
		check(mirrors.count >= 1, "DsMirrorView installed (right band)");
		check(scrollers.count == mirrors.count, "one scroller + one mirror per editor");

		// 200-line fixture so there is something to scroll
		std::string text;
		for (int i = 0; i < 200; ++i)
			text += "fixture line " + std::to_string(i) + "\n";
		FILE* f = fopen(kFixturePath.UTF8String, "w");
		if (f) { fwrite(text.data(), 1, text.size(), f); fclose(f); }
		npp(NPPM_DOOPEN, 0, (intptr_t)kFixturePath.UTF8String);
		next(2, 1.8);   // pure wait across the DOOPEN churn
		break;
	}
	case 2: {   // editor -> band sync
		sci(SCI_SETFIRSTVISIBLELINE, 50);
		next(3, 0.8);   // > one 300 ms poll tick
		break;
	}
	case 3: {
		NSView* scrollerView = frontmostOnScreen(viewsOfClass(@"DsScrollerView"));
		check(scrollerView != nil, "fixture tab has an on-screen scroller band");
		NSScroller* scroller = scrollerView ? [scrollerView valueForKey:@"scroller"] : nil;
		check(scroller != nil, "band exposes its NSScroller");
		if (scroller) {
			const intptr_t first = sci(SCI_GETFIRSTVISIBLELINE);
			const intptr_t onScreen = sci(SCI_LINESONSCREEN);
			const intptr_t lines = sci(SCI_GETLINECOUNT);
			const double expected = (double)first / std::max<intptr_t>(1, lines - onScreen);
			char line[160];
			snprintf(line, sizeof(line), "editor->band sync (scroller %.3f, expected ~%.3f)",
				scroller.doubleValue, expected);
			check(std::fabs(scroller.doubleValue - expected) < 0.15, line);
			check(scroller.knobProportion > 0.01 && scroller.knobProportion < 0.9,
				"knob proportion reflects page/total");
		}

		// band -> editor: the scroller action only reacts to real mouse
		// hitParts (correct), so exercise the wheel path with a synthetic
		// scroll event sent at the band view. Knob drag stays a visual check.
		g_firstBeforeDrag = sci(SCI_GETFIRSTVISIBLELINE);
		if (scrollerView) {
			CGEventRef cgEvent = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, 10);
			NSEvent* wheel = [NSEvent eventWithCGEvent:cgEvent];
			CFRelease(cgEvent);
			if (wheel)
				[scrollerView scrollWheel:wheel];
		}
		next(4, 0.5);
		break;
	}
	case 4: {
		const intptr_t first = sci(SCI_GETFIRSTVISIBLELINE);
		char line[128];
		snprintf(line, sizeof(line), "band->editor wheel sync (first visible %ld -> %ld)",
			(long)g_firstBeforeDrag, (long)first);
		check(g_firstBeforeDrag == 50 && first != 50, line);

		// toggle off: bands give their space back
		check(invokePluginCommand("Dual Scrollbars", "Displays a double scrollbar"),
			"toggle command found in the menu");
		next(5, 0.8);
		break;
	}
	case 5: {
		check(onScreenCount(viewsOfClass(@"DsScrollerView")) == 0, "bands hidden after toggle off");
		invokePluginCommand("Dual Scrollbars", "Displays a double scrollbar");
		next(6, 0.8);
		break;
	}
	case 6: {
		check(onScreenCount(viewsOfClass(@"DsScrollerView")) >= 1, "bands back after toggle on");
		g_scrollersBeforeClose = (int)viewsOfClass(@"DsScrollerView").count;
		sci(SCI_SETSAVEPOINT);
		npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
		next(7, 1.8);   // pure wait across the close churn
		break;
	}
	case 7: {
		const int scrollers = (int)viewsOfClass(@"DsScrollerView").count;
		char line[128];
		snprintf(line, sizeof(line), "band views destroyed on close (%d -> %d)",
			g_scrollersBeforeClose, scrollers);
		check(scrollers == g_scrollersBeforeClose - 1, line);
		finish();
		break;
	}
	}
}

// ---------------------------------------------------------------------------

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) {
	g_npp = data;
}

NPP_EXPORT const char* getName() {
	return "DsProbe";
}

static void probeNoop() {}

NPP_EXPORT FuncItem* getFuncsArray(int* count) {
	strncpy(g_item[0]._itemName, "DsProbe (no-op)", sizeof(g_item[0]._itemName) - 1);
	g_item[0]._pFunc = &probeNoop;
	g_item[0]._pShKey = nullptr;
	*count = 1;
	return g_item;
}

NPP_EXPORT void beNotified(SCNotification* notification) {
	if (notification->nmhdr.code != NPPN_READY)
		return;
	mkdir("/tmp/claude-502", 0755);
	mkdir(kDir, 0755);
	char path[256];
	snprintf(path, sizeof(path), "%s/ds-probe.log", kDir);
	g_log = fopen(path, "w");
	logLine("DsProbe start");
	g_pump = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer*) { pump(); }];
	[NSRunLoop.mainRunLoop addTimer:g_pump forMode:NSRunLoopCommonModes];
	next(1, 1.5);
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
	return 1;
}

NPP_EXPORT int isUnicode() {
	return 1;
}

} // extern "C"
