// nori payload: loaded into Dock.app by loader. Serves a line protocol on a unix socket.
// Lines: "S wid x y [lo hi]"  set target; payload eases the window there. lo…hi: see place
//        "T wid a b c d tx ty"  transform
//        "M wid x y [lo hi]"   move (immediate)
//        "A wid alpha"         alpha (immediate)
//        "E wid from to"       alpha eases from `from` to `to`, on the same curve as S
//        "O wid order rel"     order
//        "D wid m11 m12 … m44"  3D transform (CATransform3D, row by row); identity resets
//        "Y spring target goal sid0 sid1 …"  Space layout, see step_layout: Spaces of the display top to bottom,
//                              the index to center, overview goal (1 open, 0 plain), and 1 to move on a spring
//                              (overview) or 0 to ease like windows (a Space switch)
//        "G progress velocity" a running Space layout follows a swipe: progress held there until the next "Y"
//        "F focus velocity"    the same for the (fractional) index of the Space at the center
//        "Q seq"               number of the next "Y", echoed back in its "layout-done"
//        "Z scale"             size of the Spaces in the overview, from the next frame on; comes before each "Y"
// Back to the daemon, on its control socket (daemon/Control.swift), see notify_daemon:
//        "payload\tlayout-done\t<seq>"             a Space layout ended; the strip may look at windows again
//        "payload\tresize-settled\t<wid>\t<width>"  a width stretch reached its goal; the app can be resized now
//        "payload\tdesktops\t<0|1>"                  whether "N" and "C" work on this macOS
//        "payload\thooks\t<names>"                 after each "P": the hooks that didn't go in, comma-separated, or none
//        "R wid width"         width animation, see resize_t. S and M for that window move its center meanwhile.
//        "W wid width"         the app has resized that window to `width` (the end of a width animation)
//        "X wid sid"           move the window to Space sid
//        "P pid"               daemon pid. Vertical Spaces are on only while that process is alive.
//        "I 1|0"               instant: Dock's switch frames get identity transforms (no slide) until "I 0"
//        "B"                   empties the table of displays, see displays[]
//        "B x y w h uuid sid0 sid1 …"  adds a display to it: its frame, its id for macOS and its Spaces
//        "U x y w h sid0 sid1 …"  clips those Spaces to that frame: a display changed, see 'U'
//        "L display"           the display animations are timed to
//        "N display"           a new Desktop on that display, see find_desktop_code
//        "C sid"               removes that Desktop; its windows go to the display's first one
//        "V number"            switches to that Desktop, counted across displays: what "Switch to Desktop N" runs
//        "H wid width r g b a" a border around that window, see border_t; width 0 removes it
//        "K n"                 Mission Control's advisory while Spaces are scaled, an opening held n − 1 frames
//                              after it; 0 neither. 2 by default. See step_layout
// Also turns the native Spaces slide vertical, see hook_space_transform.
// Animation runs here on a user-interactive queue, so the daemon sends one line per window, not one per frame.
// Frames come from CVDisplayLink (vsync), and each frame moves all windows in one SLS transaction.
// Only windows still moving stay in the table; a new target starts from the window's real position.
// ponytail: fixed table of 128 moving windows; display link runs while idle (empty tick), stop it if Dock CPU matters.

#include <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <ptrauth.h>
#include <crt_externs.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <mach-o/getsect.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <signal.h>
#include <unistd.h>
#include "glide.h"
#include "lines.h"

extern int SLSMainConnectionID(void);
extern CGError SLSGetWindowBounds(int cid, uint32_t wid, CGRect *frame);
extern CGError SLSSetWindowTransform(int cid, uint32_t wid, CGAffineTransform t);
// SLSMoveWindowWithGroup is exactly SLSTransactionCreate + this + commit(0); point is passed by value (d0/d1).
extern CFTypeRef SLSTransactionCreate(int cid);
extern CGError SLSTransactionMoveWindowWithGroup(CFTypeRef transaction, uint32_t wid, CGPoint point);
extern CGError SLSTransactionCommit(CFTypeRef transaction, int synchronous);
// What Mission Control tells WindowServer: 1 Expose animating, 2 shown and still, 4 off (docs/WINDOWSERVER.md).
extern void SLSTransactionSetClientAdvisory(CFTypeRef transaction, uint64_t advisory);
extern CGError SLSSetWindowAlpha(int cid, uint32_t wid, float alpha);
extern CGError SLSOrderWindow(int cid, uint32_t wid, int order, uint32_t rel_wid);
// Works only from Dock's connection on macOS 27; the daemon's own connection gets the window left where it is.
extern void SLSMoveWindowsToManagedSpace(int cid, CFArrayRef wids, uint64_t sid);
// The matrix is 16 doubles, same layout as CATransform3D.
extern CGError SLSTransactionSetWindowTransform3D(CFTypeRef transaction, uint32_t wid, const double *m);
extern CGError SLSTransactionShowSpace(CFTypeRef transaction, uint64_t sid);
extern CGError SLSTransactionHideSpace(CFTypeRef transaction, uint64_t sid);
extern CGError SLSTransactionSetSpaceShape(CFTypeRef transaction, uint64_t sid, CFTypeRef region);
extern CGError SLSTransactionSetSpaceTransform(CFTypeRef transaction, uint64_t sid, uint32_t unknown, const CGAffineTransform *t);
extern CFTypeRef CGRegionCreateWithRect(CGRect rect);
extern bool CGRegionIsEmpty(CFTypeRef region);
extern CGError CGSGetRegionBounds(CFTypeRef region, CGRect *bounds);
extern uint64_t SLSGetActiveSpace(int cid);
extern uint64_t SLSManagedDisplayGetCurrentSpace(int cid, CFStringRef display);
extern int SLSSpaceGetType(int cid, uint64_t sid);  // 0 desktop, 4 fullscreen (an app's own Space)
extern CFArrayRef SLSCopySpacesForWindows(int cid, int mask, CFArrayRef wids);
extern CGError SLSGetWindowTags(int cid, uint32_t wid, uint64_t *tags, int bits);
extern CGError SLSGetWindowLevel(int cid, uint32_t wid, int *level);
extern CGError SLSSetWindowLevel(int cid, uint32_t wid, int level);
extern CGError SLSTransactionSetWindowShape(CFTypeRef transaction, uint32_t wid, CFTypeRef region);
extern CFTypeRef SLSWindowQueryWindows(int cid, CFArrayRef wids, int options);
extern CFTypeRef SLSWindowQueryResultCopyWindows(CFTypeRef query);
extern int SLSWindowIteratorGetCount(CFTypeRef iterator);
extern CFArrayRef SLSWindowIteratorGetCornerRadii(CFTypeRef iterator, long index);

#define MAX_ANIMS 128

typedef struct {
    uint32_t wid;
    CGPoint cur, v;  // v in points per second
    CGPoint goal;
    double lo, hi;
} anim_t;

static dispatch_queue_t queue;
static CVDisplayLinkRef display_link;
static anim_t anims[MAX_ANIMS];
static pid_t daemon_pid;

// While a Space layout runs, its transforms win over Dock's (Dock may be switching underneath).
// ponytail: written on the payload queue, read on Dock's threads without a lock; a torn read lasts one frame.
#define MAX_SPACES 32
static bool overview_active;
static struct { uint64_t sid; CGAffineTransform t; } overview[MAX_SPACES];
static int overview_count;
// Windows on every Space (a status bar, borders, PiP), found when a layout starts. WindowServer draws them with
// one Space, so they slid with it; hold_sticky takes that Space's transform back out.
static struct { uint32_t wid; CGPoint origin; } sticky[MAX_ANIMS];
static int sticky_count;
static __thread bool in_step_layout;  // the hook is called from step_layout, not by Dock
static bool dock_switching;           // Dock's own switch has begun and the current Space hasn't changed yet
static uint64_t dock_current;         // the Space Dock is making current (nori_current_space) until that is committed, or 0
static uint64_t dock_from;            // the current Space when Dock's switch began (dock_switch_began)
static CFTypeRef dock_first;          // Dock's transaction in which its switch began, until step_layout's next frame
static bool instant;                  // "I 1": Dock's switch gets identity transforms, so the new Space just appears
static bool advisory_on = true;       // "K n": Mission Control's advisory while Spaces are scaled, see step_layout,
static int warm_frames = 1;           // and an opening held n − 1 frames after it; "K 0" neither. Default "K 2"
static uint64_t advisory = 4;         // the advisory last sent

// Space layout: the overview and Space switches, animated here on vsync like windows.
// focus is the (fractional) index at the screen center; progress 0 is plain Spaces, 1 the overview.
// Dock still switches the current Space: the daemon presses its shortcut, and the hooks give Dock's frames ours.
static double overview_scale = 0.4;
#define OVERVIEW_GAP 48.0
// Several displays: each Space's slide and overview go by its own display. The daemon sends the table ("B"), so nothing
// here asks WindowServer from a hook. It is empty with one display: the main display, the active Space.
// ponytail: written on the payload queue, read on Dock's threads without a lock, like overview[]; a torn read lasts a frame.
#define MAX_DISPLAYS 8
static struct { CGRect frame; CFStringRef uuid; uint64_t spaces[MAX_SPACES]; int count; } displays[MAX_DISPLAYS];
static int display_count;
static CGRect layout_screen;     // the display the running layout is on
static CFStringRef layout_uuid;  // and its id, NULL with one display
static CGDirectDisplayID link_display;  // what "L" last set, on link_queue
// CVDisplayLink holds its lock through on_frame, which waits for the payload queue: whatever takes that lock (setting
// the display) runs on its own queue, never on the payload one.
static dispatch_queue_t link_queue;

static int display_index(uint64_t sid)
{
    for (int i = 0; i < display_count; i++) {
        for (int k = 0; k < displays[i].count; k++) if (displays[i].spaces[k] == sid) return i;
    }
    return -1;
}

static CGRect space_screen(uint64_t sid)
{
    int i = display_index(sid);
    return i < 0 ? CGDisplayBounds(CGMainDisplayID()) : displays[i].frame;
}

// One string per display for good: a hook may be reading the one in use.
static CFStringRef display_uuid(const char *text)
{
    static CFStringRef known[32];
    CFStringRef uuid = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    for (int i = 0; i < 32; i++) {
        if (!known[i]) return known[i] = uuid;
        if (CFEqual(known[i], uuid)) { CFRelease(uuid); return known[i]; }
    }
    return uuid;
}

// A late frame shows most on the spring's largest step: at most 11% of the way here, 16% at 0.28 (docs/WINDOWSERVER.md).
static double window_stiffness = GLIDE_STIFFNESS;  // "J": animation-speed
#define SPRING_RESPONSE 0.4  // seconds per oscillation, like SwiftUI's .spring(response:dampingFraction:)
#define SPRING_DAMPING 0.78
static uint64_t layout_spaces[MAX_SPACES];
static int layout_count;  // 0: no layout running
static int layout_target;
static double layout_goal;
static bool layout_spring;
static bool layout_follow;  // a 4-finger swipe holds progress ("G"); the next "Y" lets go
static bool focus_follow;   // a 3-finger swipe holds focus ("F"); the next "Y" lets go
static double layout_focus, layout_progress, focus_velocity, progress_velocity;
// The last swipe value ("G", "F") and when it came (ns). Values come at the trackpad's rate, not the display's:
// shown as they come, some frames got none and the next two, so the layout chases where the finger is now.
static double finger_progress, finger_focus;
static uint64_t finger_progress_at, finger_focus_at;
static uint64_t layout_started;  // ns
static bool layout_dropped;      // a layout starts on another display: this one ends here, see step_layout
static long layout_seq;          // from "Q", for "layout-done"
static char control_path[256];   // the daemon's control socket
static char hooks_failed[256];   // for "hooks", see hook()
static dispatch_queue_t notify_queue;

// One request per connection, like nori-msg. Off the animation queue, and dropped if the daemon isn't listening.
// The reply (none for these) is read to the end before closing, so the daemon never writes to a closed socket.
static void notify_daemon(const char *format, ...)
{
    char *line;
    va_list args;
    va_start(args, format);
    if (vasprintf(&line, format, args) < 0) line = NULL;
    va_end(args);
    if (!line) return;
    dispatch_async(notify_queue, ^{
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un addr = { .sun_family = AF_UNIX };
        snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", control_path);
        if (fd >= 0 && connect(fd, (struct sockaddr *) &addr, sizeof(addr)) == 0) {
            write(fd, line, strlen(line));
            char buf[256];
            while (read(fd, buf, sizeof(buf)) > 0) {}
        }
        if (fd >= 0) close(fd);
        free(line);
    });
}

static int anim_count;

// Windows drawn away from their real place, see place.
// ponytail: fixed table; a window past its end is just drawn where it really is.
typedef struct {
    uint32_t wid;
    double shift;
} shift_t;
static shift_t shifts[512];
static int shift_count;

static int shift_index(uint32_t wid)
{
    for (int i = 0; i < shift_count; i++) if (shifts[i].wid == wid) return i;
    return -1;
}

static double shift_of(uint32_t wid)
{
    int i = shift_index(wid);
    return i < 0 ? 0 : shifts[i].shift;
}

static void shift_set(uint32_t wid, double shift)
{
    int i = shift_index(wid);
    if (i >= 0 && shift == 0) shifts[i] = shifts[--shift_count];
    else if (i >= 0) shifts[i].shift = shift;
    else if (shift != 0 && shift_count < 512) shifts[shift_count++] = (shift_t){ wid, shift };
}

// Puts a window at p, its real x kept in lo…hi: with another display around, WindowServer hands a window to the
// display its center gets to, and past every display to the main one's Space, whatever moved it, and the app then
// jumps it to a place of its own (docs/WINDOWSERVER.md). So a column past the screen edge stays really on its display,
// a window transform draws the rest of the way, and its display clips that. Without lo…hi this is a plain move.
// The shift is whole: a transform's fraction would resample the window, and a shown column would blur.
static void place(CFTypeRef transaction, uint32_t wid, CGPoint p, double lo, double hi)
{
    double real = fmin(fmax(p.x, lo), hi), shift = round(p.x - real);
    SLSTransactionMoveWindowWithGroup(transaction, wid, CGPointMake(real, p.y));
    if (shift == shift_of(wid)) return;
    double m[16] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  -shift, 0, 0, 1 };  // screen -> window: drawn `shift` to the right
    SLSTransactionSetWindowTransform3D(transaction, wid, m);
    shift_set(wid, shift);
}

// Width animations ("R"). The window is stretched by a transform from its real width to the drawn one, which eases
// to `goal` centered on cx; the real window is at the left edge it lands on from the start (stretch_place). Once
// settled the daemon sets AXPosition there before AXSize (setFrame), and that moves nothing.
// While the stretch eases, the real width is not read back: guessing it from SLSGetWindowBounds then made the stretch
// run away and the window land off center. The app keeps its width until the stretch settles; then the daemon
// resizes it and says so with "W", and the stretch is dropped. Once settled, the window's own width is watched too
// (see tick): the app draws its new width before "W" can come.
typedef struct {
    uint32_t wid;
    double drawn, goal, real;  // widths
    double cx, cx_goal;        // screen x of the center
    uint64_t started;
    bool notified;             // "resize-settled" sent for this goal
    double drawn_v, cx_v;      // per second
} resize_t;
static resize_t resizes[MAX_ANIMS];
static int resize_count;

static resize_t *resize_for(uint32_t wid)
{
    for (int i = 0; i < resize_count; i++) {
        if (resizes[i].wid == wid) return &resizes[i];
    }
    return NULL;
}

static anim_t *anim_for(uint32_t wid, bool create)
{
    for (int i = 0; i < anim_count; i++) {
        if (anims[i].wid == wid) return &anims[i];
    }
    if (!create || anim_count == MAX_ANIMS) return NULL;
    anims[anim_count] = (anim_t){0};
    return &anims[anim_count++];
}

static void anim_drop(uint32_t wid)
{
    for (int i = 0; i < anim_count; i++) {
        if (anims[i].wid == wid) { anims[i] = anims[--anim_count]; return; }
    }
}

// The speed a window had under "M" (a swipe, a mouse drag), for the "S" that follows to start at: from rest the strip
// stopped dead as the fingers lifted, then set off again. Measured over 30 ms or more, as lines come in bunches.
typedef struct {
    uint32_t wid;
    CGPoint from, v;
    uint64_t from_at, at;  // ns
} throw_t;
static throw_t throws[MAX_ANIMS];
#define THROW_STALE 100000000ull  // ns without an "M": a new drag next time
#define THROW_MAX 10000.0         // points per second, against a bunch of lines measured over too short a time

static void throw_note(uint32_t wid, CGPoint p)
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    throw_t *t = NULL;
    for (int i = 0; i < MAX_ANIMS && !t; i++) if (throws[i].wid == wid) t = &throws[i];
    for (int i = 0; i < MAX_ANIMS && !t; i++) if (now - throws[i].at > THROW_STALE) t = &throws[i];
    if (!t) return;
    if (t->wid != wid || now - t->at > THROW_STALE) {
        *t = (throw_t){ wid, p, CGPointZero, now, now };
        return;
    }
    t->at = now;
    double dt = (now - t->from_at) / 1e9;
    if (dt < 0.03) return;
    t->v = CGPointMake(fmax(-THROW_MAX, fmin(THROW_MAX, (p.x - t->from.x) / dt)), fmax(-THROW_MAX, fmin(THROW_MAX, (p.y - t->from.y) / dt)));
    t->from = p;
    t->from_at = now;
}

static CGPoint throw_take(uint32_t wid)
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < MAX_ANIMS; i++) {
        if (throws[i].wid != wid) continue;
        throws[i].wid = 0;
        return now - throws[i].at < 60000000 ? throws[i].v : CGPointZero;
    }
    return CGPointZero;
}

// Alpha fades ("E"). The start comes from the daemon: it set the alpha it is fading from, so nothing is read back.
typedef struct {
    uint32_t wid;
    float cur, goal;
    double v;
} fade_t;
static fade_t fades[MAX_ANIMS];
static int fade_count;

static void fade_drop(uint32_t wid)
{
    for (int i = 0; i < fade_count; i++) {
        if (fades[i].wid == wid) { fades[i] = fades[--fade_count]; return; }
    }
}

// Borders ("H"): a stroke around a window, in a window of Dock's, a WALayerKitWindow. That is how Dock gets a transparent
// window out of layers; its init makes it click-through too (docs/WINDOWSERVER.md, "A border drawn by Dock"). It stands on
// the target's one Space, so a slide or the overview carries it along. tick moves it in the transaction that moves the
// target, so it isn't a frame late; what the app does by itself shows in border_poll, a frame late at most.
// ponytail: made and released for each window that gains or loses one, keep a few around if a focus change ever shows it.
// A window of Dock's stays above every window of its level, nothing orders it (docs), so a border stands one level below
// its target: the stroke lies outside the target, in the strip's gap, and whatever is over there covers it.
// ponytail: a window the target overlaps covers the stroke too; a gap narrower than the stroke hides that side of it.
#define BORDER_GAP 1.5  // between the stroke and the window, as Mission Control's outline
#define BORDER_TAGS 0x200  // as ShowFrontWindowsController's highlight window
typedef struct {
    uint32_t target, wid;  // wid 0: being made on Dock's main queue
    id window;
    CALayer *ring;
    CGRect frame;          // the target's, as drawn
    double width;
    uint64_t sid;
    int age;               // frames since its Space was checked
    bool moved;            // this frame's transaction moves it: not for border_poll, whose read comes before the commit
} border_t;
static border_t borders[MAX_ANIMS];
static int border_count;

static border_t *border_for(uint32_t target)
{
    for (int i = 0; i < border_count; i++) if (borders[i].target == target) return &borders[i];
    return NULL;
}

// WindowServer's radius of a window. Its getter gives one value four times over.
static double corner_radius(int cid, uint32_t wid)
{
    double radius = 0;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
    CFArrayRef wids = CFArrayCreate(NULL, (const void **) &number, 1, &kCFTypeArrayCallBacks);
    CFTypeRef query = SLSWindowQueryWindows(cid, wids, 0);
    CFTypeRef iterator = query ? SLSWindowQueryResultCopyWindows(query) : NULL;
    if (iterator && SLSWindowIteratorGetCount(iterator) > 0) {
        CFArrayRef radii = SLSWindowIteratorGetCornerRadii(iterator, 0);
        if (radii && CFArrayGetCount(radii) > 0) CFNumberGetValue(CFArrayGetValueAtIndex(radii, 0), kCFNumberDoubleType, &radius);
        if (radii) CFRelease(radii);
    }
    if (iterator) CFRelease(iterator);
    if (query) CFRelease(query);
    CFRelease(wids);
    CFRelease(number);
    return radius;
}

// The border around a frame, into a transaction, inside a CATransaction. It keeps the target's shift (place), so it is
// drawn where the target is and really is where the target really is. Only a new size touches the shape and the layer.
static void border_to(CFTypeRef transaction, border_t *b, CGRect frame)
{
    if (!b->wid || CGRectEqualToRect(frame, b->frame)) return;
    double outset = b->width + BORDER_GAP, shift = shift_of(b->target);
    CGRect outer = CGRectInset(frame, -outset, -outset);
    if (!CGSizeEqualToSize(frame.size, b->frame.size)) {
        CFTypeRef region = CGRegionCreateWithRect(CGRectMake(0, 0, outer.size.width, outer.size.height));
        SLSTransactionSetWindowShape(transaction, b->wid, region);
        CFRelease(region);
        b->ring.frame = CGRectMake(0, 0, outer.size.width, outer.size.height);
    }
    SLSTransactionMoveWindowWithGroup(transaction, b->wid, CGPointMake(outer.origin.x - shift, outer.origin.y));
    if (shift != shift_of(b->wid)) {
        double m[16] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  -shift, 0, 0, 1 };
        SLSTransactionSetWindowTransform3D(transaction, b->wid, m);
        shift_set(b->wid, shift);
    }
    b->frame = frame;
    b->moved = true;
}

static void border_begin(void)
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
}

static void border_end(void)
{
    [CATransaction commit];
    [CATransaction flush];
}

static void border_style(border_t *b, double width, CGColorRef color)
{
    b->ring.borderColor = color;
    b->ring.borderWidth = width;
    b->ring.cornerRadius = corner_radius(SLSMainConnectionID(), b->target) + width + BORDER_GAP;
}

// On the target's Space. The target may leave for another Space at any time.
static void border_join_space(border_t *b)
{
    int cid = SLSMainConnectionID(), level = 0;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &b->target);
    CFArrayRef wids = CFArrayCreate(NULL, (const void **) &number, 1, &kCFTypeArrayCallBacks);
    CFArrayRef spaces = SLSCopySpacesForWindows(cid, 7, wids);
    uint64_t sid = 0;
    if (spaces && CFArrayGetCount(spaces) > 0) CFNumberGetValue(CFArrayGetValueAtIndex(spaces, 0), kCFNumberSInt64Type, &sid);
    if (spaces) CFRelease(spaces);
    CFRelease(wids);
    CFRelease(number);
    if (!sid || sid == b->sid) return;
    b->sid = sid;
    number = CFNumberCreate(NULL, kCFNumberSInt32Type, &b->wid);
    wids = CFArrayCreate(NULL, (const void **) &number, 1, &kCFTypeArrayCallBacks);
    SLSMoveWindowsToManagedSpace(cid, wids, sid);
    CFRelease(wids);
    CFRelease(number);
    SLSGetWindowLevel(cid, b->target, &level);
    SLSSetWindowLevel(cid, b->wid, level - 1);
    SLSOrderWindow(cid, b->wid, 1, 0);
}

static void border_drop(int i)
{
    border_t b = borders[i];
    borders[i] = borders[--border_count];
    if (!b.wid) return;  // border_add sees it is gone
    SLSOrderWindow(SLSMainConnectionID(), b.wid, 0, 0);
    shift_set(b.wid, 0);
    dispatch_async(dispatch_get_main_queue(), ^{
        [b.ring removeFromSuperlayer];
        [b.ring release];
        [b.window release];
        [CATransaction flush];
    });
}

// Dock's windows are made on its main queue. The entry waits on the payload's queue with no wid until then.
static void border_add(uint32_t target, double width, CGColorRef color)
{
    Class class = objc_getClass("WALayerKitWindow");
    SEL init = sel_registerName("initWithFrame:connection:display:scaleFactor:tags:level:");
    CGRect frame;
    if (!class || !class_getInstanceMethod(class, init)) { NSLog(@"nori: no WALayerKitWindow, no borders"); return; }
    if (border_count == MAX_ANIMS || SLSGetWindowBounds(SLSMainConnectionID(), target, &frame) != kCGErrorSuccess) return;
    borders[border_count++] = (border_t){ .target = target, .width = width, .frame = CGRectNull };
    CGColorRetain(color);
    dispatch_async(dispatch_get_main_queue(), ^{
        double outset = width + BORDER_GAP;
        CGDirectDisplayID display = CGMainDisplayID();
        uint32_t count = 0;
        CGGetDisplaysWithRect(frame, 1, &display, &count);
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
        float scale = mode ? (float) CGDisplayModeGetPixelWidth(mode) / (float) CGDisplayModeGetWidth(mode) : 2;
        if (mode) CGDisplayModeRelease(mode);
        id window = ((id (*)(id, SEL, CGRect, uint32_t, uint32_t, float, uint64_t, int)) objc_msgSend)(
            ((id (*)(Class, SEL)) objc_msgSend)(class, sel_registerName("alloc")),
            init, CGRectInset(frame, -outset, -outset), SLSMainConnectionID(), display, scale, BORDER_TAGS, 0);
        CALayer *ring = [[CALayer alloc] init];
        ring.cornerCurve = kCACornerCurveContinuous;
        [((CALayer *(*)(id, SEL)) objc_msgSend)(window, sel_registerName("layer")) addSublayer:ring];
        dispatch_async(queue, ^{
            border_t *b = border_for(target);
            if (!window || !b || b->wid) {
                dispatch_async(dispatch_get_main_queue(), ^{ [ring release]; [window release]; });
                CGColorRelease(color);
                return;
            }
            b->window = window;
            b->ring = ring;
            b->wid = ((uint32_t (*)(id, SEL)) objc_msgSend)(window, sel_registerName("wid"));
            b->frame = CGRectNull;
            CFTypeRef transaction = SLSTransactionCreate(SLSMainConnectionID());
            border_begin();
            border_style(b, b->width, color);
            CGRect now;
            if (transaction && SLSGetWindowBounds(SLSMainConnectionID(), target, &now) == kCGErrorSuccess) {
                now.origin.x += shift_of(target);
                border_to(transaction, b, now);
            }
            if (transaction) { SLSTransactionCommit(transaction, 0); CFRelease(transaction); }
            border_end();
            border_join_space(b);
            CGColorRelease(color);
        });
    });
}

// What moved without the payload moving it: the app, or the user. A window the payload is moving is done in tick.
// ponytail: asks WindowServer once per border per frame; on a lot of windows, ask less often or take its window events.
static void border_poll(CFTypeRef *transaction)
{
    int cid = SLSMainConnectionID();
    for (int i = border_count - 1; i >= 0; i--) {
        border_t *b = &borders[i];
        bool moved = b->moved;
        b->moved = false;
        if (!b->wid || moved || anim_for(b->target, false) || resize_for(b->target)) continue;
        CGRect frame;
        if (SLSGetWindowBounds(cid, b->target, &frame) != kCGErrorSuccess) { border_drop(i); continue; }  // closed, though it can go on answering: the daemon checks too
        frame.origin.x += shift_of(b->target);
        if (!CGRectEqualToRect(frame, b->frame)) {
            if (!*transaction) *transaction = SLSTransactionCreate(cid);
            if (*transaction) border_to(*transaction, b, frame);
            b->moved = false;
        }
        if (++b->age >= 30) {
            b->age = 0;
            border_join_space(b);
        }
    }
}

static void spring(double *x, double *velocity, double goal, double dt)
{
    double stiffness = pow(2 * M_PI / SPRING_RESPONSE, 2), friction = 4 * M_PI * SPRING_DAMPING / SPRING_RESPONSE;
    *velocity += (stiffness * (goal - *x) - friction * *velocity) * dt;
    *x += *velocity * dt;
}

// Halfway each frame to where the finger is by now: the last value moved on by its speed, at most 50 ms ahead
// so a pause in the values doesn't run off. ponytail: lags the finger by about a frame; less halving, less lag.
static void chase(double *x, double value, double velocity, uint64_t at, uint64_t now)
{
    *x += (value + velocity * fmin((now - at) / 1e9, 0.05) - *x) * 0.5;
}

// The Space the sticky windows go with: the one that last became shown (step_layout makes that the target), but
// from the start of Dock's own switch until the current Space changes the current one, as in Dock's slide (seen: they
// vanished while Dock's frames had stopped and the current Space was still the old one).
// A fullscreen Space doesn't take them in Dock's switch: they stay with the desktop side of it. Leaving one, they
// were drawn with the target desktop from the switch's start, while the current Space was still the fullscreen one
// (recorded: a status bar a whole Space off, -1692 pt, or -725 in the overview, for ~0.3 s until the change).
// ponytail: entering one, they are held with the desktop it came from; only seen as a 0.12 s jump, not traced.
static bool is_fullscreen(uint64_t sid) { return SLSSpaceGetType(SLSMainConnectionID(), sid) == 4; }

// The current Space of the layout's display, whichever display has focus.
static uint64_t layout_current(void)
{
    return layout_uuid ? SLSManagedDisplayGetCurrentSpace(SLSMainConnectionID(), layout_uuid) : SLSGetActiveSpace(SLSMainConnectionID());
}

static bool in_layout(uint64_t sid)
{
    for (int i = 0; i < layout_count; i++) if (layout_spaces[i] == sid) return true;
    return false;
}

static uint64_t held_space(void)
{
    uint64_t target = layout_spaces[layout_target];
    if (!dock_switching) return target;
    uint64_t current = layout_current();
    if (!is_fullscreen(current)) return current;
    if (!is_fullscreen(target)) return target;
    return dock_from && !is_fullscreen(dock_from) ? dock_from : current;
}

// Dock's frames came in during this layout: its own switch has begun. Called from Dock's threads (the hooks).
static void dock_switch_began(void)
{
    if (dock_switching) return;
    dock_from = layout_current();
    dock_switching = true;
}

// One frame of the Space layout. It ends once it has settled back at plain Spaces and Dock's switch is over
// (or after a second): only the centered Space stays shown, untransformed, and Dock animates on its own again.
// dt is one display frame, not the time since the last callback: callbacks come unevenly, frames don't.
static void step_layout(double dt)
{
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    dock_first = NULL;  // Dock's first switch frame is behind us; its transaction's address may be reused
    if (layout_follow) chase(&layout_progress, finger_progress, progress_velocity, finger_progress_at, now);
    if (focus_follow) chase(&layout_focus, finger_focus, focus_velocity, finger_focus_at, now);
    // An opening waits warm_frames after the advisory goes out, for WindowServer to flatten the windows before the scale
    // first changes (the first scaled frame came 50 ms late). Not under a finger: it would lag.
    static int warmed;
    if (advisory == 4) warmed = 0;
    bool hold = advisory_on && layout_goal > 0 && !layout_follow && warmed < warm_frames;
    if (hold) warmed++;
    if (hold) {
        // progress stays at 0 this frame; the transaction below still carries the advisory
    } else if (layout_spring) {
        for (; dt > 0; dt -= 1.0 / 240) {  // small substeps keep the spring stable
            if (!layout_follow) spring(&layout_progress, &progress_velocity, layout_goal, fmin(dt, 1.0 / 240));
            if (!focus_follow) spring(&layout_focus, &focus_velocity, layout_target, fmin(dt, 1.0 / 240));
        }
    } else {  // a Space switch: like windows, a swipe's speed carried on
        if (!layout_follow) glide(&layout_progress, &progress_velocity, layout_goal, dt);
        if (!focus_follow) glide(&layout_focus, &focus_velocity, layout_target, dt);
    }
    bool settled = !layout_follow && !focus_follow && fabs(layout_goal - layout_progress) < 0.001 && fabs(layout_target - layout_focus) < 0.001
        && fabs(progress_velocity) < 0.01 && fabs(focus_velocity) < 0.01;
    if (settled) {
        layout_progress = layout_goal;
        layout_focus = layout_target;
    }
    uint64_t current = layout_current();
    // Dock's change is committed: this frame takes the sticky windows to the target, see nori_current_space. Not into
    // a fullscreen Space: they don't go there, and stay with the desktop side (held_space) until the next switch.
    if (current == dock_current && !is_fullscreen(current)) {
        dock_switching = false;
        dock_current = 0;
    }
    bool done = layout_dropped || (settled && layout_goal == 0 && (current == layout_spaces[layout_target] || now - layout_started > 1000000000));
    // Our slide is over, Dock's switch isn't: the sticky windows still go with the old Space (held_space). It is put
    // where the target is, under it, so that when the current Space changes they pass from one untransformed Space
    // to another. With the old Space a screen away they left the screen for 2–4 frames at that change (recorded).
    bool old_home = settled && layout_goal == 0 && dock_switching && current != layout_spaces[layout_target];

    // Their own frames every frame: one may move meanwhile (a PiP dragged), and the hook undoes from these.
    bool sticky_moved = false;
    for (int i = 0; i < sticky_count; i++) {
        CGRect frame;
        if (SLSGetWindowBounds(SLSMainConnectionID(), sticky[i].wid, &frame) != kCGErrorSuccess) continue;
        sticky_moved |= !CGPointEqualToPoint(frame.origin, sticky[i].origin);
        sticky[i].origin = frame.origin;
    }
    // While Spaces are scaled, WindowServer is told what Mission Control tells it, and then keeps each window flattened
    // (its layer tree drawn once into one texture) instead of drawing every app's layers again at each new scale. Bound
    // to Dock's connection: a Dock that goes takes it along. "K 0" leaves it out, to compare.
    uint64_t want = !advisory_on || done || (layout_goal == 0 && layout_progress == 0) ? 4 : settled ? 2 : 1;
    // An overview open and still: the same transforms again only made WindowServer redraw the whole screen every frame
    // (docs/WINDOWSERVER.md). Once nothing has changed for half a second, a commit a second will do.
    // ponytail: the commit a second is for a change of Dock's this misses; drop it once none shows.
    static struct { double progress, focus, scale; int count, target; uint64_t spaces[MAX_SPACES]; CGRect screen; } last;
    static int still_frames;
    bool same = settled && !done && !dock_switching && !old_home && !sticky_moved && want == advisory && last.progress == layout_progress
        && last.focus == layout_focus && last.scale == overview_scale && last.count == layout_count && last.target == layout_target
        && !memcmp(last.spaces, layout_spaces, sizeof(uint64_t) * layout_count) && CGRectEqualToRect(last.screen, layout_screen);
    still_frames = same ? still_frames + 1 : 0;
    last.progress = layout_progress;
    last.focus = layout_focus;
    last.scale = overview_scale;
    last.count = layout_count;
    last.target = layout_target;
    memcpy(last.spaces, layout_spaces, sizeof(uint64_t) * layout_count);
    last.screen = layout_screen;
    if (still_frames > 30 && still_frames % 60) return;

    CFTypeRef transaction = SLSTransactionCreate(SLSMainConnectionID());
    if (!transaction) return;
    CGRect screen = layout_screen;
    CFTypeRef region = CGRegionCreateWithRect(screen);
    double scale = 1 - (1 - overview_scale) * layout_progress;
    overview_count = layout_count;  // before the transforms: the hook looks each one up, the first frame's too
    if (want != advisory) {
        SLSTransactionSetClientAdvisory(transaction, want);
        advisory = want;
    }
    in_step_layout = true;
    for (int k = 1; k <= layout_count; k++) {  // the target last
        int i = (layout_target + k) % layout_count;
        uint64_t sid = layout_spaces[i];
        // Space transforms map screen to Space: the inverse of "scale about the screen center, then move down".
        double center_y = CGRectGetMidY(screen) + (i - layout_focus) * (screen.size.height * scale + OVERVIEW_GAP * layout_progress);
        CGAffineTransform t = { 1 / scale, 0, 0, 1 / scale,
                                CGRectGetMidX(screen) * (1 - 1 / scale), CGRectGetMidY(screen) - center_y / scale };
        // Unscaled, a whole-point slide: a fractional one and the sticky windows' undoing of it were rounded to
        // pixels each its own way, and the windows shook by a pixel.
        if (scale == 1) t.ty = round(t.ty);
        if (done || (old_home && sid == current)) t = CGAffineTransformIdentity;
        // A Space wholly off screen is hidden, so WindowServer has nothing of it to draw; the target and the current
        // one stay shown (the sticky windows go with them).
        double half = screen.size.height * scale / 2;
        bool off = !done && i != layout_target && sid != current
            && (center_y + half <= CGRectGetMinY(screen) || center_y - half >= CGRectGetMaxY(screen));
        if ((!done || i == layout_target) && !off) {
            // Sticky windows go with the Space that last became shown; showing a shown one again doesn't count.
            // So the target is hidden and shown again, in the same transaction, after the others, which also keeps
            // it on top. During Dock's switch they go with the current Space whatever was shown, and are drawn
            // over every Space anyway (docs/WINDOWSERVER.md).
            if (i == layout_target) SLSTransactionHideSpace(transaction, sid);
            // Re-shown every frame: Dock hides the old Space when its switch ends, ours may still be sliding.
            SLSTransactionShowSpace(transaction, sid);
            SLSTransactionSetSpaceShape(transaction, sid, region);
        } else {
            SLSTransactionHideSpace(transaction, sid);
        }
        overview[i].sid = sid;
        overview[i].t = t;
        SLSTransactionSetSpaceTransform(transaction, sid, 4, &t);  // 4: what Dock passes
    }
    in_step_layout = false;
    if (done) {
        overview_active = false;
        overview_count = 0;
        layout_count = 0;
        if (!layout_dropped) notify_daemon("payload\tlayout-done\t%ld\n", layout_seq);
    }
    SLSTransactionCommit(transaction, 0);
    CFRelease(transaction);
    CFRelease(region);
}

// Puts a stretch in `transaction`: the real window at the left edge it lands on (its goal centered on cx_goal), and a
// transform that draws it `drawn` wide, centered on cx. The window is moved behind its app's back, and an app learns of
// that some 100 ms later: Firefox resized before then took the size from the place it knew and jumped back there. Put
// there from the start, the app has caught up by the time the stretch settles and the daemon resizes it.
static void stretch_place(CFTypeRef transaction, resize_t *r, double y)
{
    double s = r->drawn / r->real;
    double land = r->cx_goal - r->goal / 2, left = r->cx - r->drawn / 2;
    SLSTransactionMoveWindowWithGroup(transaction, r->wid, CGPointMake(land, y));
    // Screen -> window matrix, origin at the window's top-left (docs/WINDOWSERVER.md): x scaled about the window's
    // left edge, then shifted to where it is drawn.
    double m[16] = { 1 / s, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  (land - left) / s, 0, 0, 1 };
    SLSTransactionSetWindowTransform3D(transaction, r->wid, m);
}

// A settled stretch, drawn at its goal from the real width the window has now, in a transaction of its own right away.
static void restretch(resize_t *r, int cid, CGRect b)
{
    CFTypeRef transaction = SLSTransactionCreate(cid);
    if (!transaction) return;
    stretch_place(transaction, r, b.origin.y);
    SLSTransactionCommit(transaction, 0);
    CFRelease(transaction);
}

// Drops a settled stretch whose app has the goal width now, recentered, in a transaction of its own right away.
// from_bounds: take the real width from the window's bounds (the app's resize shows there the frame it lands, see
// tick); otherwise it was just set from "W". Returns true if dropped: the entry is gone, resizes[i] is another one.
static bool finish_resize(int i, int cid, bool from_bounds)
{
    resize_t *r = &resizes[i];
    CGRect b;
    if (fabs(r->goal - r->drawn) >= 0.5 || SLSGetWindowBounds(cid, r->wid, &b) != kCGErrorSuccess) return false;
    bool changed = from_bounds && fabs(b.size.width - r->real) >= 1;
    if (changed) r->real = b.size.width;
    if (fabs(r->real - r->goal) >= 1) {
        // An app that takes the goal over a few frames (Firefox: 1225, 1156, 1093, 1090, 1089 within ~70 ms): each of
        // its widths is stretched to the goal at once, not at the next tick, where a frame drew it under the stretch
        // for the width before and the window's drawn width shook.
        if (changed) restretch(r, cid, b);
        return false;
    }
    CFTypeRef transaction = SLSTransactionCreate(cid);
    if (!transaction) return false;
    double identity[16] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };
    SLSTransactionMoveWindowWithGroup(transaction, r->wid, CGPointMake(r->cx - r->real / 2, b.origin.y));
    SLSTransactionSetWindowTransform3D(transaction, r->wid, identity);
    SLSTransactionCommit(transaction, 0);
    CFRelease(transaction);
    *r = resizes[--resize_count];
    return true;
}

// While a settled stretch waits for its app, its width is checked every millisecond, not once a frame: an app commits
// its resize mid-frame, and a frame composited before the next tick drew the new width stretched again, wider than
// the goal (seen as a flicker at the end of an Option+drag resize). Runs only while one waits.
static dispatch_source_t resize_watch;

static void watch_resizes(void)
{
    int cid = SLSMainConnectionID();
    bool waiting = false;
    for (int i = 0; i < resize_count;) {
        if (finish_resize(i, cid, true)) continue;
        if (fabs(resizes[i].goal - resizes[i].drawn) < 0.5) waiting = true;
        i++;
    }
    if (!waiting && resize_watch) {
        dispatch_source_cancel(resize_watch);
        dispatch_release(resize_watch);
        resize_watch = NULL;
    }
}

static void start_resize_watch(void)
{
    if (resize_watch) return;
    resize_watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(resize_watch, DISPATCH_TIME_NOW, NSEC_PER_MSEC, 100 * NSEC_PER_USEC);
    dispatch_source_set_event_handler(resize_watch, ^{ watch_resizes(); });
    dispatch_resume(resize_watch);
}

// A layout whose daemon is gone (a crash) would stay on: nothing sends the closing "Y", and the event tap went with
// the daemon. It closes on the Space Dock has current, asked every frame as Dock may still be switching, and
// step_layout ends it like any other, which puts Spaces and sticky windows back.
static void close_orphan_layout(void)
{
    if (!daemon_pid || kill(daemon_pid, 0) == 0) return;
    uint64_t current = SLSGetActiveSpace(SLSMainConnectionID());
    for (int i = 0; i < layout_count; i++) if (layout_spaces[i] == current) layout_target = i;
    layout_goal = 0;
    layout_spring = layout_follow = focus_follow = false;
}

static void tick(double frame)
{
    if (layout_count) {
        close_orphan_layout();
        step_layout(frame);
    }
    int kept_fades = 0;
    for (int i = 0; i < fade_count; i++) {
        fade_t f = fades[i];
        double cur = f.cur;
        glide_at(&cur, &f.v, f.goal, frame, window_stiffness);
        f.cur = cur;
        if (fabs(f.goal - cur) < 0.005 && fabs(f.v * frame) < 0.005) f.cur = f.goal; else fades[kept_fades++] = f;
        SLSSetWindowAlpha(SLSMainConnectionID(), f.wid, f.cur);
    }
    fade_count = kept_fades;
    // A daemon's borders go with it: a new one sends its own.
    if (daemon_pid && border_count && kill(daemon_pid, 0) != 0) while (border_count) border_drop(0);
    if (!anim_count && !resize_count && !border_count) return;
    CFTypeRef transaction = anim_count || resize_count ? SLSTransactionCreate(SLSMainConnectionID()) : NULL;
    if (!transaction && (anim_count || resize_count)) return;
    border_begin();
    int kept = 0;
    for (int i = 0; i < anim_count; i++) {
        anim_t a = anims[i];
        glide_at(&a.cur.x, &a.v.x, a.goal.x, frame, window_stiffness);
        glide_at(&a.cur.y, &a.v.y, a.goal.y, frame, window_stiffness);
        if (fabs(a.goal.x - a.cur.x) < 0.5 && fabs(a.goal.y - a.cur.y) < 0.5 && fabs(a.v.x * frame) < 0.5 && fabs(a.v.y * frame) < 0.5) {
            a.cur = a.goal;
        } else {
            anims[kept++] = a;
        }
        place(transaction, a.wid, a.cur, a.lo, a.hi);
        border_t *b = border_for(a.wid);
        if (b) border_to(transaction, b, (CGRect){ a.cur, b->frame.size });
    }
    anim_count = kept;
    kept = 0;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < resize_count; i++) {
        resize_t r = resizes[i];
        CGRect b;
        if (SLSGetWindowBounds(SLSMainConnectionID(), r.wid, &b) != kCGErrorSuccess) continue;  // closed
        glide_at(&r.drawn, &r.drawn_v, r.goal, frame, window_stiffness);
        glide_at(&r.cx, &r.cx_v, r.cx_goal, frame, window_stiffness);
        bool settled = fabs(r.goal - r.drawn) < 0.5 && fabs(r.cx_goal - r.cx) < 0.5 && fabs(r.drawn_v * frame) < 0.5 && fabs(r.cx_v * frame) < 0.5;
        if (settled) {
            r.drawn = r.goal;
            r.cx = r.cx_goal;
            r.drawn_v = r.cx_v = 0;
            // The app's resize shows in its bounds the frame it lands (SLSGetWindowBounds leaves window transforms out:
            // 600 under a 1.5x stretch, 900 within ~12 ms of the app's setFrame, measured). "W" comes an AX round trip
            // later, and each frame until then was drawn stretched twice: wider than the goal for a frame or more.
            if (fabs(b.size.width - r.real) >= 1) r.real = b.size.width;
        }
        // Done once the app has the width; after two seconds without "W" the daemon is gone or the app is stuck.
        bool done = settled && (fabs(r.real - r.goal) < 1 || now - r.started > 2000000000);
        if (settled && !done && !r.notified) {
            r.notified = true;
            notify_daemon("payload\tresize-settled\t%u\t%.1f\n", r.wid, r.goal);
        }
        if (done) {
            double identity[16] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };
            SLSTransactionMoveWindowWithGroup(transaction, r.wid, CGPointMake(r.cx - r.real / 2, b.origin.y));
            SLSTransactionSetWindowTransform3D(transaction, r.wid, identity);
        } else {
            stretch_place(transaction, &r, b.origin.y);
        }
        border_t *border = border_for(r.wid);
        if (border) border_to(transaction, border, CGRectMake(r.cx - r.drawn / 2, b.origin.y, r.drawn, b.size.height));
        if (!done) resizes[kept++] = r;
        if (!done && settled) start_resize_watch();
    }
    resize_count = kept;
    border_poll(&transaction);
    if (transaction) {
        SLSTransactionCommit(transaction, 0);
        CFRelease(transaction);
    }
    border_end();
}

static CVReturn on_frame(CVDisplayLinkRef link, const CVTimeStamp *now, const CVTimeStamp *out, CVOptionFlags in, CVOptionFlags *flags, void *ctx)
{
    double frame = out->videoRefreshPeriod && out->videoTimeScale ? (double) out->videoRefreshPeriod / out->videoTimeScale : 1.0 / 60;
    dispatch_sync(queue, ^{ @autoreleasepool { tick(frame); } });
    return kCVReturnSuccess;
}

static int sticky_index(uint32_t wid)
{
    for (int i = 0; i < sticky_count; i++) if (sticky[i].wid == wid) return i;
    return -1;
}

// Adds the sticky windows on the layout's display to the list. One stays in it until the layout ends, even if
// ordered out meanwhile, so it gets its identity back then. Desktop-level windows (Finder's icons) are left out.
// Frames from SLSGetWindowBounds: CGWindowList's have the Space transform and ours in them.
static void find_sticky(int cid)
{
    CGRect screen = layout_screen;
    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    for (CFIndex i = 0; windows && i < CFArrayGetCount(windows) && sticky_count < MAX_ANIMS; i++) {
        CFDictionaryRef window = CFArrayGetValueAtIndex(windows, i);
        CFNumberRef number = CFDictionaryGetValue(window, kCGWindowNumber);
        int layer = 0;
        uint32_t wid = 0;
        CGRect frame;
        CFNumberGetValue(CFDictionaryGetValue(window, kCGWindowLayer), kCFNumberIntType, &layer);
        if (layer < 0 || !CFNumberGetValue(number, kCFNumberSInt32Type, &wid) || sticky_index(wid) >= 0
            || SLSGetWindowBounds(cid, wid, &frame) != kCGErrorSuccess
            || !CGRectContainsPoint(screen, CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)))) continue;
        CFArrayRef list = CFArrayCreate(NULL, (const void **) &number, 1, &kCFTypeArrayCallBacks);
        CFArrayRef spaces = SLSCopySpacesForWindows(cid, 7, list);  // 7: all Spaces
        CFIndex count = spaces ? CFArrayGetCount(spaces) : 0;
        uint64_t tags = 0;
        // A sticky window is listed on its own display's Spaces only, so with one Desktop there on one, like any other
        // window. The tag tells them apart then. Alone it won't do: WindowServer's overlay has it too, and no Space.
        if (count > 1 || (count == 1 && SLSGetWindowTags(cid, wid, &tags, 64) == kCGErrorSuccess && (tags & (1ULL << 11)))) {
            sticky[sticky_count++] = (typeof(sticky[0])){ wid, frame.origin };
        }
        if (spaces) CFRelease(spaces);
        CFRelease(list);
    }
    if (windows) CFRelease(windows);
}

// Desktops are added and removed by Dock's own code, what + and × in Mission Control run, so that its list, its saved
// Spaces and the windows of a removed Desktop stay in step. That code is Swift, with no symbol and no Objective-C entry
// point, and Accessibility no longer shows Mission Control (docs/WINDOWSERVER.md). So it is found by its instructions,
// addresses masked out. On a macOS where they differ nothing is found, and the daemon offers neither.
// ponytail: instruction patterns of macOS 27, a new macOS may want new ones.
typedef struct { uint32_t value, mask; } op_t;
#define OP(word) { word, 0xffffffff }
#define BL { 0x94000000, 0xfc000000 }
#define B { 0x14000000, 0xfc000000 }
#define ADRP_X8 { 0x90000008, 0x9f00001f }
#define CBZ(reg) { 0xb4000000 | reg, 0xff00001f }

// Spaces.addDesktop(display id) -> ManagedSpace, self in x20: makes the Space and adds it after the display's last Desktop.
static const op_t add_desktop_ops[] = {
    OP(0xd503237f), OP(0xa9bd57f6), OP(0xa9014ff4), OP(0xa9027bfd), OP(0x910083fd), OP(0xaa0003f3),
    ADRP_X8, { 0x91000100, 0xffc003ff }, BL, BL, OP(0xaa0003f5), OP(0xaa1303e0), BL, OP(0xaa0103f3),
    OP(0xaa1403e2), OP(0xaa1503e3), BL, OP(0xaa1303e0), BL, BL, BL, OP(0xaa1503e0),
};
// The middle of × in Mission Control: loads the Spaces object, then either closes a fullscreen Space, or calls
// removeDesktop(sid, spaces, spaces, sid). That one does nothing to a display's last Desktop.
static const op_t close_desktop_ops[] = {
    ADRP_X8, { 0x91000108, 0xffc003ff }, OP(0xf9400100), CBZ(22), CBZ(0), BL, OP(0xaa0003f5), OP(0xaa1603e0),
    OP(0xaa1503e1), BL, B, CBZ(0), ADRP_X8, { 0xf9400108, 0xffc003ff }, OP(0xf8686ab6), BL, OP(0xaa0003f5),
    OP(0xaa1603e0), OP(0xaa1503e1), OP(0xaa1503e2), OP(0xaa1603e3), BL,
};
#define COUNT(ops) (sizeof(ops) / sizeof(ops[0]))

typedef void *(*add_desktop_t)(uint64_t display, __attribute__((swift_context)) void *spaces) __attribute__((swiftcall));
typedef uint64_t (*remove_desktop_t)(uint64_t sid, void *spaces, void *same, uint64_t also);
static add_desktop_t add_desktop;
static remove_desktop_t remove_desktop;
static void **dock_spaces;

// The one place in Dock's code that matches. Two would mean it isn't what we are after.
static uint32_t *find_code(const op_t *ops, size_t count)
{
    unsigned long size;
    uint32_t *text = (uint32_t *) getsectiondata((const struct mach_header_64 *) _NSGetMachExecuteHeader(), "__TEXT", "__text", &size);
    uint32_t *found = NULL;
    for (size_t i = 0; text && i + count <= size / 4; i++) {
        size_t k = 0;
        while (k < count && (text[i + k] & ops[k].mask) == ops[k].value) k++;
        if (k < count) continue;
        if (found) return NULL;
        found = text + i;
    }
    return found;
}

static void *bl_target(uint32_t *at) { return at + ((int32_t) (*at << 6) >> 6); }

// What an adrp and the add after it point at.
static void *adrp_add_target(uint32_t *at)
{
    int64_t pages = (int64_t) ((uint64_t) (((at[0] >> 29) & 3) | (((at[0] >> 5) & 0x7ffff) << 2)) << 43) >> 43;
    return (void *) (((uintptr_t) at & ~(uintptr_t) 0xfff) + (pages << 12) + ((at[1] >> 10) & 0xfff));
}

static void find_desktop_code(void)
{
    uint32_t *add = find_code(add_desktop_ops, COUNT(add_desktop_ops));
    uint32_t *close = find_code(close_desktop_ops, COUNT(close_desktop_ops));
    if (!add || !close) return;
    add_desktop = ptrauth_sign_unauthenticated((add_desktop_t) add, ptrauth_key_function_pointer, 0);
    remove_desktop = ptrauth_sign_unauthenticated((remove_desktop_t) bl_target(close + COUNT(close_desktop_ops) - 1), ptrauth_key_function_pointer, 0);
    dock_spaces = adrp_add_target(close);
}

static void handle_line(char *line)
{
    int cid = SLSMainConnectionID();
    uint32_t wid;
    switch (line[0]) {
    case 'S': {
        CGPoint goal;
        double lo = -INFINITY, hi = INFINITY;
        if (sscanf(line + 1, "%u %lf %lf %lf %lf", &wid, &goal.x, &goal.y, &lo, &hi) >= 3) {
            resize_t *r = resize_for(wid);
            if (r) { r->cx_goal = goal.x + r->goal / 2; break; }  // the resize owns this window's position
            anim_t *a = anim_for(wid, true);
            if (!a) break;
            if (a->wid != wid) {
                CGRect frame;
                a->wid = wid;
                a->cur = SLSGetWindowBounds(cid, wid, &frame) == kCGErrorSuccess ? CGPointMake(frame.origin.x + shift_of(wid), frame.origin.y) : goal;
                a->v = throw_take(wid);
            }
            a->goal = goal;
            a->lo = lo;
            a->hi = hi;
        }
        break;
    }
    case 'T': {
        CGAffineTransform t;
        if (sscanf(line + 1, "%u %lf %lf %lf %lf %lf %lf", &wid, &t.a, &t.b, &t.c, &t.d, &t.tx, &t.ty) == 7) {
            SLSSetWindowTransform(cid, wid, t);
        }
        break;
    }
    case 'M': {
        CGPoint p;
        double lo = -INFINITY, hi = INFINITY;
        if (sscanf(line + 1, "%u %lf %lf %lf %lf", &wid, &p.x, &p.y, &lo, &hi) >= 3) {
            resize_t *r = resize_for(wid);
            if (r) { r->cx = r->cx_goal = p.x + r->goal / 2; r->cx_v = 0; break; }
            anim_drop(wid);  // a running ease would pull the window back every frame
            throw_note(wid, p);
            CFTypeRef transaction = SLSTransactionCreate(cid);
            if (!transaction) break;
            place(transaction, wid, p, lo, hi);
            border_t *b = border_for(wid);
            border_begin();
            if (b) border_to(transaction, b, (CGRect){ p, b->frame.size });
            SLSTransactionCommit(transaction, 0);
            CFRelease(transaction);
            border_end();
        }
        break;
    }
    case 'A': {
        float alpha;
        if (sscanf(line + 1, "%u %f", &wid, &alpha) == 2) {
            fade_drop(wid);  // a running fade would overwrite it next frame
            SLSSetWindowAlpha(cid, wid, alpha);
        }
        break;
    }
    case 'E': {
        float from, to;
        if (sscanf(line + 1, "%u %f %f", &wid, &from, &to) == 3) {
            fade_t *f = NULL;
            for (int i = 0; i < fade_count; i++) if (fades[i].wid == wid) f = &fades[i];
            if (!f) {
                if (fade_count == MAX_ANIMS) { SLSSetWindowAlpha(cid, wid, to); break; }
                f = &fades[fade_count++];
                *f = (fade_t){ wid, from, to };
            }
            f->goal = to;  // a running fade keeps its current alpha and turns to the new goal
        }
        break;
    }
    case 'O': {
        int order;
        uint32_t rel;
        if (sscanf(line + 1, "%u %d %u", &wid, &order, &rel) == 3) {
            SLSOrderWindow(cid, wid, order, rel);
        }
        break;
    }
    case 'Y': {
        char *rest;
        bool use_spring = strtol(line + 1, &rest, 10);
        int target = (int) strtol(rest, &rest, 10);
        double goal = strtod(rest, &rest);
        uint64_t spaces[MAX_SPACES];
        int count = 0;
        for (char *end; count < MAX_SPACES; rest = end) {
            uint64_t sid = strtoull(rest, &end, 10);
            if (end == rest) break;
            spaces[count++] = sid;
        }
        if (target < 0 || target >= count) break;
        // ponytail: one layout at a time. One on another display ends where it is, with its target shown; two
        // displays sliding at once would need this file's layout state per display.
        CGRect screen = space_screen(spaces[target]);
        if (layout_count && !CGRectEqualToRect(screen, layout_screen)) {
            layout_dropped = true;
            step_layout(0);
            layout_dropped = false;
        }
        int on = display_index(spaces[target]);
        layout_screen = screen;
        layout_uuid = on < 0 ? NULL : displays[on].uuid;
        if (!layout_count) {
            // Start from what is on screen now: the current Space centered, no overview.
            uint64_t active = layout_current();
            layout_focus = target;
            for (int i = 0; i < count; i++) if (spaces[i] == active) layout_focus = i;
            layout_progress = progress_velocity = focus_velocity = 0;
            sticky_count = 0;
            dock_switching = false;
            dock_current = 0;
            dock_from = 0;
            dock_first = NULL;
        }
        find_sticky(cid);  // every "Y": one opened meanwhile (a PiP) is held from here on
        memcpy(layout_spaces, spaces, sizeof(spaces));
        layout_count = count;
        layout_target = target;
        layout_goal = goal;
        layout_spring = use_spring;
        layout_follow = false;
        focus_follow = false;
        layout_started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        overview_active = true;
        break;
    }
    case 'F': {
        // Same as "G" for the Space at the center: a 3-finger swipe moves through Spaces.
        double focus, velocity;
        if (layout_count && sscanf(line + 1, "%lf %lf", &focus, &velocity) == 2) {
            finger_focus = focus;
            focus_velocity = velocity;
            focus_follow = true;
            layout_started = finger_focus_at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        break;
    }
    case 'G': {
        // The swipe leads progress (see chase) and sets its speed, per second, so a following "Y" springs on with it.
        double progress, velocity;
        if (layout_count && sscanf(line + 1, "%lf %lf", &progress, &velocity) == 2) {
            finger_progress = progress;
            progress_velocity = velocity;
            layout_follow = true;
            layout_started = finger_progress_at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        break;
    }
    case 'B': {
        CGRect frame;
        char uuid[64];
        int used = 0;
        if (line[1] == '\0') { display_count = 0; break; }
        if (display_count == MAX_DISPLAYS || sscanf(line + 1, "%lf %lf %lf %lf %63s %n", &frame.origin.x, &frame.origin.y,
                                                    &frame.size.width, &frame.size.height, uuid, &used) != 5) break;
        typeof(displays[0]) *d = &displays[display_count];
        d->frame = frame;
        d->uuid = display_uuid(uuid);
        d->count = 0;
        char *rest = line + 1 + used;
        for (char *end; d->count < MAX_SPACES; rest = end) {
            uint64_t sid = strtoull(rest, &end, 10);
            if (end == rest) break;
            d->spaces[d->count++] = sid;
        }
        display_count++;
        break;
    }
    case 'U': {
        // A Space keeps the last shape it was given. step_layout gives each its display's frame, and after the display
        // changes (another monitor, another resolution) the Space stayed clipped to the old frame: the top-left part
        // of the screen shown, the rest black. A running layout shapes its Spaces itself every frame.
        CGRect frame;
        int used = 0;
        if (overview_active || sscanf(line + 1, "%lf %lf %lf %lf %n", &frame.origin.x, &frame.origin.y,
                                      &frame.size.width, &frame.size.height, &used) != 4) break;
        CFTypeRef transaction = SLSTransactionCreate(SLSMainConnectionID());
        if (!transaction) break;
        CFTypeRef region = CGRegionCreateWithRect(frame);
        char *rest = line + 1 + used;
        for (char *end;; rest = end) {
            uint64_t sid = strtoull(rest, &end, 10);
            if (end == rest) break;
            SLSTransactionSetSpaceShape(transaction, sid, region);
        }
        SLSTransactionCommit(transaction, 0);
        CFRelease(transaction);
        CFRelease(region);
        break;
    }
    case 'L': {
        // Vsync of the display that is moving, not of the first one the link found. On link_queue: set from this queue,
        // it waited for the link's lock while the link, inside on_frame, waited for this queue. A display unplugged or
        // switched to another input (a new display to time to, WindowServer slow meanwhile) hung both for good: windows
        // stopped moving, and Dock's main thread hung behind them on the link's lock at the next display change.
        CGDirectDisplayID display = (CGDirectDisplayID) strtoul(line + 1, NULL, 10);
        if (display) dispatch_async(link_queue, ^{
            if (display != link_display && CVDisplayLinkSetCurrentCGDisplay(display_link, display) == kCVReturnSuccess) link_display = display;
        });
        break;
    }
    case 'P': {
        pid_t pid = atoi(line + 1);
        if (pid != daemon_pid) instant = false;  // a daemon that died within the second of its "I 1" sends no "I 0"
        daemon_pid = pid;
        // On every "P": the first may beat the daemon's control socket.
        notify_daemon("payload\thooks\t%s\n", hooks_failed);
        notify_daemon("payload\tdesktops\t%d\n", add_desktop != NULL);
        break;
    }
    case 'N': {
        uint64_t display = strtoull(line + 1, NULL, 10);
        if (add_desktop) dispatch_async(dispatch_get_main_queue(), ^{
            void *space = add_desktop(display, *dock_spaces);
            if (space) CFRelease(space);
        });
        break;
    }
    case 'V': {
        long number = strtol(line + 1, NULL, 10);
        if (dock_spaces) dispatch_async(dispatch_get_main_queue(), ^{
            ((BOOL (*)(id, SEL, long)) objc_msgSend)(*(id *) dock_spaces, sel_registerName("switchToUserSpace:"), number - 1);
        });
        break;
    }
    case 'C': {
        uint64_t sid = strtoull(line + 1, NULL, 10);
        if (remove_desktop) dispatch_async(dispatch_get_main_queue(), ^{ remove_desktop(sid, *dock_spaces, *dock_spaces, sid); });
        break;
    }
    case 'I':
        instant = atoi(line + 1);
        break;
    case 'J': {
        double speed = strtod(line + 1, NULL);
        if (speed >= 0.25 && speed <= 4) window_stiffness = GLIDE_STIFFNESS * speed * speed;
        break;
    }
    case 'K': {
        int n = atoi(line + 1);
        advisory_on = n > 0;
        warm_frames = n > 1 ? n - 1 : 0;
        break;
    }
    case 'Q':
        layout_seq = atol(line + 1);
        break;
    case 'Z': {
        double scale = strtod(line + 1, NULL);
        if (scale > 0 && scale <= 1) overview_scale = scale;  // the transforms divide by it
        break;
    }
    case 'R': {
        double width;
        if (sscanf(line + 1, "%u %lf", &wid, &width) == 2 && width > 0) {
            resize_t *r = resize_for(wid);
            if (!r) {
                CGRect b;
                if (resize_count == MAX_ANIMS || SLSGetWindowBounds(cid, wid, &b) != kCGErrorSuccess) break;
                r = &resizes[resize_count++];
                // No resize running, so no transform: these bounds are the real ones.
                *r = (resize_t){ wid, b.size.width, width, b.size.width, CGRectGetMidX(b), CGRectGetMidX(b), 0 };
                // ponytail: its transform goes, so a window still drawn away from its real place (place) jumps there.
                shift_set(wid, 0);
            }
            r->goal = width;
            r->notified = false;
            r->started = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            anim_drop(wid);  // the resize moves this window now
        }
        break;
    }
    case 'X': {
        unsigned long long sid;
        if (sscanf(line + 1, "%u %llu", &wid, &sid) == 2) {
            anim_drop(wid);
            border_t *b = border_for(wid);
            if (b) b->age = 30;  // after the target, on the next frame
            CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
            CFArrayRef list = CFArrayCreate(NULL, (const void **) &number, 1, &kCFTypeArrayCallBacks);
            SLSMoveWindowsToManagedSpace(cid, list, sid);
            CFRelease(list);
            CFRelease(number);
        }
        break;
    }
    case 'W': {
        double width;
        if (sscanf(line + 1, "%u %lf", &wid, &width) == 2 && width > 0) {
            resize_t *r = resize_for(wid);
            if (!r) break;
            r->real = width;
            // The app already shows the new width, and the stretch on top of it would draw it scaled twice until
            // the next frame: if the stretch has settled there, drop it and recenter now.
            finish_resize((int) (r - resizes), cid, false);
        }
        break;
    }
    case 'H': {
        double width = 0, r = 0, g = 0, b = 0, a = 1;
        if (sscanf(line + 1, "%u %lf %lf %lf %lf %lf", &wid, &width, &r, &g, &b, &a) < 2) break;
        border_t *border = border_for(wid);
        if (width <= 0) {
            if (border) border_drop((int) (border - borders));
            break;
        }
        CGColorRef color = CGColorCreateSRGB(r, g, b, a);
        if (!border) border_add(wid, width, color);
        else if (border->wid) {
            bool resized = width != border->width;
            border->width = width;
            border_begin();
            border_style(border, width, color);
            if (resized) {
                // Through border_to's size check, with the new outset.
                CGRect frame = border->frame;
                border->frame = CGRectNull;
                CFTypeRef transaction = SLSTransactionCreate(cid);
                if (transaction) {
                    border_to(transaction, border, frame);
                    SLSTransactionCommit(transaction, 0);
                    CFRelease(transaction);
                }
            }
            border_end();
        }
        CGColorRelease(color);
        break;
    }
    case 'D': {
        double m[16];
        if (sscanf(line + 1, "%u %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf %lf", &wid,
                   &m[0], &m[1], &m[2], &m[3], &m[4], &m[5], &m[6], &m[7],
                   &m[8], &m[9], &m[10], &m[11], &m[12], &m[13], &m[14], &m[15]) == 17) {
            CFTypeRef transaction = SLSTransactionCreate(cid);
            if (!transaction) break;
            SLSTransactionSetWindowTransform3D(transaction, wid, m);
            SLSTransactionCommit(transaction, 0);
            CFRelease(transaction);
        }
        break;
    }
    }
}

static void queue_line(char *line)
{
    char *copy = strdup(line);
    dispatch_async(queue, ^{ handle_line(copy); free(copy); });
}

// Owner only, like the daemon's control socket: these lines move windows from inside Dock. chmod rather than umask,
// which is Dock's whole process's.
static void *serve(void *arg)
{
    const char *path = (const char *) arg;
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
    unlink(path);
    if (bind(server, (struct sockaddr *) &addr, sizeof(addr)) != 0 || chmod(path, 0600) != 0 || listen(server, 4) != 0) {
        return NULL;
    }
    for (;;) {
        int client = accept(server, NULL, NULL);
        if (client < 0) continue;
        uid_t uid;
        gid_t gid;
        if (getpeereid(client, &uid, &gid) != 0 || uid != getuid()) {
            close(client);
            continue;
        }
        char buf[4096];
        size_t have = 0;
        ssize_t n;
        while ((n = read(client, buf + have, sizeof(buf) - have)) > 0) {
            have = take_lines(buf, have + n, queue_line);
            if (have == sizeof(buf)) have = 0;  // a line longer than the buffer is dropped; none of ours comes near
        }
        close(client);
    }
    return NULL;
}

// Vertical Spaces and the overview. Each frame of a Space switch Dock calls, for both Spaces,
// SLSTransactionSetSpaceTransform(transaction, sid, u32, const CGAffineTransform *) with a horizontal slide and
// SLSTransactionSetSpaceShape(transaction, sid, CGRegionRef) with a matching horizontal clip.
// Dock's __DATA_CONST (its import table) can't be made writable, so we patch each function's first 16 bytes
// in Dock's copy of SkyLight: "ldr x16, #8; br x16; <stub>". The stub swaps one argument for ours,
// runs the 4 displaced prologue instructions and jumps back to fn + 16.
// Works because Dock is CS_DEBUGGED after injection, so a modified code page doesn't kill it.
// ponytail: prologues are checked byte for byte; another macOS build with different ones goes without that hook, and
// the daemon lists it with what that costs (hookLosses, daemon/Payload.swift).
__attribute__((visibility("hidden"))) void *nori_transform_resume, *nori_shape_resume, *nori_current_resume, *nori_hide_resume;
extern char nori_transform_stub[], nori_transform_prologue[], nori_shape_stub[], nori_shape_prologue[];
extern char nori_current_stub[], nori_current_prologue[], nori_hide_stub[], nori_hide_prologue[];

static bool daemon_alive(void)
{
    // The patch stays in Dock after the daemon quits or crashes; Dock's own animation comes back then.
    return daemon_pid && kill(daemon_pid, 0) == 0;
}

// Undoing the held Space's transform (held_space), ours or Dock's, puts the sticky windows back where they are.
// WindowServer draws a window of a transformed Space from a whole point, so that is what gets undone: undoing the
// exact place left them a fraction of a point off, blurred, and shaking as the fraction changed. Up to 1/256 below a
// whole point counts as that point (docs/WINDOWSERVER.md).
static double undo_offset(double origin, double t, double a)
{
    double o = floor(origin);
    return floor((o - t) / a + 1.0 / 256) - o;
}

static void hold_sticky(CFTypeRef transaction, const CGAffineTransform *t)
{
    for (int i = 0; i < sticky_count; i++) {
        CGPoint o = sticky[i].origin;
        // Screen -> window, origin at the window's top-left (docs/WINDOWSERVER.md), after t (screen -> Space): t undone.
        double m[16] = { 1 / t->a, 0, 0, 0,  0, 1 / t->d, 0, 0,  0, 0, 1, 0,  undo_offset(o.x, t->tx, t->a), undo_offset(o.y, t->ty, t->d), 0, 1 };
        SLSTransactionSetWindowTransform3D(transaction, sticky[i].wid, m);
    }
}

// Pure horizontal translations (the slide) become vertical. Scaled ones (Mission Control) pass through.
__attribute__((visibility("hidden"), used))
const CGAffineTransform *nori_space_transform(const CGAffineTransform *t, uint64_t sid, CFTypeRef transaction)
{
    static __thread CGAffineTransform vertical;
    // A layout runs to its end even if the daemon is gone, so the sticky windows get their identity back.
    if (overview_active && in_layout(sid)) {
        // Dock's first frame: the sticky windows still go with the Space that last became shown (the target), and
        // over to the current one from the next frame (recorded in the overview: a frame one slot off, -725, when
        // this frame already undid the current one). Dock transforms both Spaces in that transaction.
        if (!in_step_layout && !dock_switching) dock_first = transaction;
        if (!in_step_layout) dock_switch_began();
        uint64_t held = transaction == dock_first ? layout_spaces[layout_target] : held_space();
        for (int i = 0; i < overview_count; i++) {
            if (overview[i].sid != sid) continue;
            if (sid == held) hold_sticky(transaction, &overview[i].t);
            return &overview[i].t;
        }
    }
    if (!daemon_alive()) return t;
    if (instant) return &CGAffineTransformIdentity;  // no slide: both Spaces in place, the shown one on top
    if (!t || t->a != 1 || t->b != 0 || t->c != 0 || t->d != 1 || t->tx == 0) return t;
    CGRect screen = space_screen(sid);
    vertical = *t;
    vertical.ty += t->tx * screen.size.height / screen.size.width;
    vertical.tx = 0;
    return &vertical;
}

// SLSTransactionSetManagedDisplayCurrentSpace(transaction, display uuid, sid): the last call of Dock's switch. The old
// Space stays shown (nori_hide_space), so the sticky windows stay on it once this is committed, and they stay undone
// for it: undoing the new Space here left them off screen until the next step_layout, 25-30 ms later (recorded), and
// hiding and showing it here does nothing, it comes before the change. That step_layout takes them over in one
// transaction. The switch ends then, not at the next "Y": the overview is one layout through many switches.
__attribute__((visibility("hidden"), used))
void nori_current_space(CFTypeRef transaction, uint64_t sid)
{
    (void) transaction;
    if (overview_active && in_layout(sid)) dock_current = sid;
}

// SLSTransactionHideSpace(transaction, sid): Dock hides the Space it leaves in the transaction that ends its switch,
// and entering a fullscreen Space it hides every desktop. Mid-layout that blanked those Spaces for a frame, until
// step_layout showed them again (recorded in the overview: one Space, or all desktops, gone for one sample). While
// a layout runs its Spaces are ours: Dock's hides of them are dropped, and step_layout hides them when it ends.
// Returns 1 to drop the call (the stub returns kCGErrorSuccess without running it).
__attribute__((visibility("hidden"), used))
int nori_hide_space(uint64_t sid)
{
    if (!overview_active || in_step_layout) return 0;
    for (int i = 0; i < overview_count; i++) if (overview[i].sid == sid) return 1;
    return 0;
}

// A full-height clip narrower than the screen (the slide) becomes a full-width one, scaled like the transform.
// ponytail: uses the region's bounding box; fine for Dock's rectangular slide clips.
__attribute__((visibility("hidden"), used))
CFTypeRef nori_space_shape(CFTypeRef region, uint64_t sid)
{
    static __thread CFTypeRef replaced;
    if (!region || !daemon_alive()) return region;
    CGRect screen = space_screen(sid);
    CGRect box;
    if ((overview_active && in_layout(sid)) || instant) {
        box = screen;
    } else {
        if (CGRegionIsEmpty(region) || CGSGetRegionBounds(region, &box) != kCGErrorSuccess) return region;
        if (box.size.height < screen.size.height || box.size.width >= screen.size.width) return region;
        CGFloat k = screen.size.height / screen.size.width;
        box = CGRectMake(screen.origin.x, screen.origin.y + (box.origin.x - screen.origin.x) * k, screen.size.width, box.size.width * k);
    }
    if (replaced) CFRelease(replaced);
    replaced = CGRegionCreateWithRect(box);
    return replaced;
}

// Each stub: save the args, call the C function with (the arg to swap, sid), put its result in place of that arg,
// restore the rest and fall into the original prologue.
__asm__(
    ".text\n"
    ".p2align 2\n"
    ".private_extern _nori_transform_stub\n"
    "_nori_transform_stub:\n"
    "    stp x29, x30, [sp, #-48]!\n"
    "    mov x29, sp\n"
    "    stp x0, x1, [sp, #16]\n"
    "    stp x2, x3, [sp, #32]\n"
    "    mov x2, x0\n"  // the transaction
    "    mov x0, x3\n"  // x1 is sid
    "    bl _nori_space_transform\n"
    "    mov x3, x0\n"
    "    ldp x0, x1, [sp, #16]\n"
    "    ldr x2, [sp, #32]\n"
    "    ldp x29, x30, [sp], #48\n"
    ".private_extern _nori_transform_prologue\n"
    "_nori_transform_prologue:\n"
    "    pacibsp\n"
    "    stp d9, d8, [sp, #-0x40]!\n"
    "    stp x22, x21, [sp, #0x10]\n"
    "    stp x20, x19, [sp, #0x20]\n"
    "    adrp x16, _nori_transform_resume@PAGE\n"
    "    ldr x16, [x16, _nori_transform_resume@PAGEOFF]\n"
    "    br x16\n"
    ".p2align 2\n"
    ".private_extern _nori_shape_stub\n"
    "_nori_shape_stub:\n"
    "    stp x29, x30, [sp, #-32]!\n"
    "    mov x29, sp\n"
    "    stp x0, x1, [sp, #16]\n"
    "    mov x0, x2\n"  // x1 is sid
    "    bl _nori_space_shape\n"
    "    mov x2, x0\n"
    "    ldp x0, x1, [sp, #16]\n"
    "    ldp x29, x30, [sp], #32\n"
    ".private_extern _nori_shape_prologue\n"
    "_nori_shape_prologue:\n"
    "    pacibsp\n"
    "    sub sp, sp, #0x50\n"
    "    stp x22, x21, [sp, #0x20]\n"
    "    stp x20, x19, [sp, #0x30]\n"
    "    adrp x16, _nori_shape_resume@PAGE\n"
    "    ldr x16, [x16, _nori_shape_resume@PAGEOFF]\n"
    "    br x16\n"
    ".p2align 2\n"
    ".private_extern _nori_current_stub\n"
    "_nori_current_stub:\n"
    "    stp x29, x30, [sp, #-48]!\n"
    "    mov x29, sp\n"
    "    stp x0, x1, [sp, #16]\n"
    "    str x2, [sp, #32]\n"
    "    mov x1, x2\n"  // (transaction, sid)
    "    bl _nori_current_space\n"
    "    ldp x0, x1, [sp, #16]\n"
    "    ldr x2, [sp, #32]\n"
    "    ldp x29, x30, [sp], #48\n"
    ".private_extern _nori_current_prologue\n"
    "_nori_current_prologue:\n"
    "    pacibsp\n"
    "    stp x22, x21, [sp, #-0x30]!\n"
    "    stp x20, x19, [sp, #0x10]\n"
    "    stp x29, x30, [sp, #0x20]\n"
    "    adrp x16, _nori_current_resume@PAGE\n"
    "    ldr x16, [x16, _nori_current_resume@PAGEOFF]\n"
    "    br x16\n"
    // Not a swap: nori_hide_space says whether to skip the call. Skipped, it returns 0 (kCGErrorSuccess) to the
    // caller straight away; nothing was signed yet (pacibsp is in the prologue), so a plain ret is right.
    ".p2align 2\n"
    ".private_extern _nori_hide_stub\n"
    "_nori_hide_stub:\n"
    "    stp x29, x30, [sp, #-32]!\n"
    "    mov x29, sp\n"
    "    stp x0, x1, [sp, #16]\n"
    "    mov x0, x1\n"  // the sid
    "    bl _nori_hide_space\n"
    "    mov x9, x0\n"
    "    ldp x0, x1, [sp, #16]\n"
    "    ldp x29, x30, [sp], #32\n"
    "    cbnz w9, 1f\n"
    "    b _nori_hide_prologue\n"
    "1:\n"
    "    mov w0, #0\n"  // kept shown: no hide, no error
    "    ret\n"
    ".private_extern _nori_hide_prologue\n"
    "_nori_hide_prologue:\n"
    "    pacibsp\n"
    "    stp x20, x19, [sp, #-0x20]!\n"
    "    stp x29, x30, [sp, #0x10]\n"
    "    add x29, sp, #0x10\n"
    "    adrp x16, _nori_hide_resume@PAGE\n"
    "    ldr x16, [x16, _nori_hide_resume@PAGEOFF]\n"
    "    br x16\n"
);

static void hook_failed(const char *name)
{
    size_t used = strlen(hooks_failed);
    snprintf(hooks_failed + used, sizeof(hooks_failed) - used, "%s%s", used ? "," : "", name);
}

static void hook(const char *name, char *prologue, void *stub, void **resume)
{
    uint8_t *fn = ptrauth_strip(dlsym(RTLD_DEFAULT, name), ptrauth_key_asia);
    if (!fn || memcmp(fn, prologue, 16) != 0) {
        NSLog(@"nori: %s not hooked: prologue differs", name);
        hook_failed(name);
        return;
    }
    *resume = fn + 16;
    uint32_t patch[4] = { 0x58000050, 0xd61f0200 };  // ldr x16, #8; br x16
    memcpy(&patch[2], &stub, sizeof(stub));

    // Stop Dock's other threads so none runs code on the page while it is writable.
    thread_act_array_t threads;
    mach_msg_type_number_t count = 0;
    thread_t self = mach_thread_self();
    task_threads(mach_task_self(), &threads, &count);
    for (mach_msg_type_number_t i = 0; i < count; i++) if (threads[i] != self) thread_suspend(threads[i]);

    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t) fn, sizeof(patch), false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr == KERN_SUCCESS) {
        memcpy(fn, patch, sizeof(patch));
        kr = vm_protect(mach_task_self(), (vm_address_t) fn, sizeof(patch), false, VM_PROT_READ | VM_PROT_EXECUTE);
        sys_icache_invalidate(fn, sizeof(patch));
    }

    for (mach_msg_type_number_t i = 0; i < count; i++) {
        if (threads[i] != self) thread_resume(threads[i]);
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t) threads, count * sizeof(thread_t));
    mach_port_deallocate(mach_task_self(), self);
    NSLog(@"nori: %s %s (kr=%d)", name, kr == KERN_SUCCESS ? "hooked" : "not hooked", kr);
    if (kr != KERN_SUCCESS) hook_failed(name);
}

__attribute__((constructor))
static void nori_payload_init(void)
{
    static char path[256];
    snprintf(path, sizeof(path), "/tmp/nori_%s.socket", getenv("USER") ?: "user");
    snprintf(control_path, sizeof(control_path), "/tmp/nori-ctl_%s.socket", getenv("USER") ?: "user");
    notify_queue = dispatch_queue_create("nori.notify", DISPATCH_QUEUE_SERIAL);
    queue = dispatch_queue_create("nori.anim", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    link_queue = dispatch_queue_create("nori.link", DISPATCH_QUEUE_SERIAL);
    hook("SLSTransactionSetSpaceTransform", nori_transform_prologue, nori_transform_stub, &nori_transform_resume);
    hook("SLSTransactionSetSpaceShape", nori_shape_prologue, nori_shape_stub, &nori_shape_resume);
    hook("SLSTransactionSetManagedDisplayCurrentSpace", nori_current_prologue, nori_current_stub, &nori_current_resume);
    hook("SLSTransactionHideSpace", nori_hide_prologue, nori_hide_stub, &nori_hide_resume);
    CVDisplayLinkCreateWithActiveCGDisplays(&display_link);
    CVDisplayLinkSetOutputCallback(display_link, on_frame, NULL);
    CVDisplayLinkStart(display_link);
    find_desktop_code();
    NSLog(@"nori: Dock's Desktop code %s", add_desktop ? "found" : "not found");
    pthread_t thread;
    pthread_create(&thread, NULL, serve, path);
    pthread_detach(thread);
}
