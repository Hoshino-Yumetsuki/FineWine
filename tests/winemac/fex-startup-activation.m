/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Nothing imported from AppKit. The only simulated actions are counters on fake objects.
 * All .inc files except runtime 0146 are extracted verbatim by fex-startup-activation.py.
 */
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include "wsd_protocol.h"
#include "finewine-surface.h"
#define LOG(...) ((void)0)
#define NSWindow FakeWindow
#define NSScreen FakeScreen
#define NSWorkspace FakeWorkspace
#define NSRunningApplication FakeProcess
#define NSProcessInfo FakeTime
#define NSApp fakeApplication
#define NSWindowOcclusionStateVisible 2u
#define HIDE_DELAY_NS (100 * NSEC_PER_MSEC)
static BOOL g_ever_active,g_terminate_pending,g_under_overlay,g_cursor_resigning;
static uint64_t g_hide_gen;
static NSMutableSet *g_clients;
static const char *control, *focusControl;
static unsigned countJobs, cooperative, forced, logged, orders;
static void (^jobs[64])(void);
static uint64_t due[64], clockNS;
static void later(uint64_t delay, int queue, void (^cb)(void)) {
  assert((delay==NSEC_PER_SEC || delay==HIDE_DELAY_NS) && queue==27 && countJobs<64);
  due[countJobs]=clockNS+delay; jobs[countJobs++]=[cb copy];
}
static void advance(uint64_t t) {
  assert(clockNS<=t);clockNS=t;
  for (unsigned i=0;i<countJobs;i++) if (jobs[i] && due[i]<=t) { jobs[i]();jobs[i]=nil; }
}
#define dispatch_get_main_queue() 27
#define dispatch_time(now,delta) (delta)
#define dispatch_after later
#if TRIAL
static const char *fake_value(const char *key) {
  if (!strcmp(key,"FINEWINE_ACTIVATION_FIXES")) return focusControl;
  assert(!strcmp(key,"FINEWINE_FORCE_ACTIVATION"));return control;
}
#define getenv fake_value
#endif
@interface FakeTime : NSObject
+ (instancetype)processInfo;
- (NSTimeInterval)systemUptime;
@end
@implementation FakeTime
+ (instancetype)processInfo { return [self new]; }
- (NSTimeInterval)systemUptime { return 5.+clockNS/1e9; }
@end
@interface FakeProcess : NSObject @end
@implementation FakeProcess @end
@interface FakeWorkspace : NSObject
@property(strong) FakeProcess *frontmostApplication;
+ (instancetype)sharedWorkspace;
@end
static FakeWorkspace *workspace;
@implementation FakeWorkspace
+ (instancetype)sharedWorkspace { return workspace; }
@end
@interface FakeScreen : NSObject
@property CGFloat backingScaleFactor;
@property NSRect frame;
@end
@implementation FakeScreen @end
@interface FakeLayer : NSObject
@property BOOL hidden;
@property(weak) FakeLayer *superlayer;
@end
@implementation FakeLayer @end
@interface FakeWindow : NSObject
@property(weak) id delegate;
@property(weak) FakeWindow *parentWindow;
@property(strong) NSObject *attachedSheet, *screen;
@property(copy) NSArray *childWindows;
@property BOOL miniaturized,onActiveSpace,ignoresMouseEvents,visible;
@property(readonly) BOOL keyWindow;
- (void)makeKeyWindow;
@property CGFloat alphaValue,backingScaleFactor;
@property unsigned occlusionState;
@property NSRect frame;
- (NSRect)contentRectForFrameRect:(NSRect)f;
- (BOOL)canBecomeKeyWindow;
@end
@implementation FakeWindow
- (NSRect)contentRectForFrameRect:(NSRect)f {return f;}
- (BOOL)canBecomeKeyWindow {return NO;}
- (BOOL)keyWindow { return NO; }
- (void)makeKeyWindow { abort(); }
@end
@interface WsdNSWindow : FakeWindow
@property BOOL noActivate,clientRestore;
- (BOOL)canBecomeMainWindow;
@end
@implementation WsdNSWindow
#include "keys.inc"
@end
typedef WsdNSWindow FWOverlayWindow;
@interface FakeApp : NSObject
@property(getter=isActive) BOOL active;
@property BOOL hidden;
@property(strong) FakeWindow *modalWindow, *keyWindow;
@end
@implementation FakeApp
- (void)activate { cooperative++; }
- (void)activateIgnoringOtherApps:(BOOL)ignored { assert(ignored && !self.active && !g_ever_active);forced++; }
@end
static FakeApp *NSApp;
@class WsdClient;
typedef struct { double x,y; } WsdScale;
static unsigned fits,resizeFits,keeps,reads,scheduled;
#if DOCK_PENDING
#define NSEventModifierFlagCommand (1u << 20)
#define NSEventModifierFlagCapsLock (1u << 16)
@interface NSEvent : NSObject
@property unsigned modifierFlags;
@property(strong) NSWindow *window;
@end
@implementation NSEvent
+ (unsigned)modifierFlags { return 0; }
+ (NSPoint)mouseLocation { return NSMakePoint(150,200); }
@end
static BOOL g_injecting __attribute__((unused)), hit;
@class WsdWindow;
static __weak WsdWindow *g_focus_plane __attribute__((unused));
static unsigned focusCount, pressCount, focusAtPress, keyCount;
#endif
@interface WsdWindow : NSObject
@property uint32_t windowId, nPresented;
@property struct fw_surface ownerTarget;
@property(weak) WsdClient *client;
@property(strong) WsdNSWindow *window;
@property(strong) FakeLayer *layer;
@property BOOL transitioning,spaceEntering,spaceExiting,isOverlay,sourceAlpha,keyed,minimizedOut,miniaturizing,overlayGone;
@property uint64_t pendingHide;
@property BOOL fullscreen, stalled, clientHidden;
#if DOCK_PENDING
@property BOOL clientMiniaturizing,clientMinimized;
@property(readonly) BOOL clientDockPending;
@property uint64_t hideAfterDock;
#endif
@property(weak) WsdWindow *popupOwner,*base;
@property(strong) WsdWindow *overlay;
- (BOOL)shown;
@end
@interface WsdClient : NSObject
@property BOOL modeCatalogue;
@property(strong) NSMutableDictionary<NSNumber *,WsdWindow *> *windows;
@property BOOL dead;
@property unsigned displays;
@property struct wsd_hello_reply last;
- (void)handle:(uint32_t)type data:(const uint8_t *)d len:(uint32_t)n;
- (void)updateAppIcon;
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra;
@end
#include "fex-test-no-catalogue.h"
static __weak WsdWindow *g_focus_wanted,*g_last_popup;
static void sync_cursor(void){}
@implementation WsdWindow
#include "shown.inc"
- (void)orderInFront:(BOOL)activate {
#if DOCK_PENDING
#include "order.inc"
#endif
  self.window.visible=YES; orders++;
}
- (void)sendResize {}
#if DOCK_PENDING
/* Drive client restore completions only: neither a second minimize nor a
 * synthetic native user event should be produced by these cases. */
- (void)minimize:(BOOL)on { abort(); }
- (void)sendEvent:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra {
  if (type == WSD_EV_FOCUS) {
    const struct wsd_window_flag *f = p;
    assert(n == sizeof(*f) && f->window_id == self.windowId && f->value == 1); focusCount++;
  } else if (type == WSD_EV_BUTTON) {
    const struct wsd_ev_button *b = p;
    assert(n == sizeof(*b) && b->window_id == self.windowId && b->x == 32 && b->y == 65);
    focusAtPress = focusCount; pressCount++;
  } else abort();
}
- (void)pressHeldModifiers {}
- (void)syncCapsLock:(BOOL)on {}
#include "key.inc"
- (void)hideNow { self.window.visible=NO; self.pendingHide=0; }
#include "dock.inc"
#else
- (void)hideSoon {self.pendingHide=++g_hide_gen;}
#endif
- (void)logState:(const char *)when {if (!strcmp(when,"show+1s")) logged++;}
- (void)fitScreen:(BOOL)rescale {fits++; if (rescale) resizeFits++;}
- (void)keepPixelsFromScale:(WsdScale)s {assert(s.x>0 && s.y>0);keeps++;}
@end
#include "watch.inc"
#if GAME_INPUT
#include "input.inc"
#endif
#if DOCK_PENDING
@interface GameWindow : WsdNSWindow @end
@implementation GameWindow
- (BOOL)keyWindow { return self == NSApp.keyWindow; }
- (void)makeKeyWindow {
  assert(!NSApp.keyWindow && NSApp.active && hit);
  NSApp.keyWindow = self; keyCount++; [self.delegate windowDidBecomeKey:nil];
}
@end
#if GAME_FOCUS
static WsdWindow *g_cursor_owner;
static unsigned g_cursor_menu_depth;
static BOOL cursor_hits(WsdWindow *w, NSPoint p) { return hit; }
#include "focus.inc"
#endif
@interface GameView : NSObject
@property(strong) WsdWindow *ww;
@end
@implementation GameView
- (uint64_t)evNs:(NSEvent *)e { return 123; }
- (void)pixelPoint:(NSEvent *)e x:(float *)x y:(float *)y { *x=32; *y=65; }
#include "button.inc"
@end
#endif
static unsigned desktopUpdates, deactivated;
typedef unsigned DWORD;
static pthread_mutex_t display_lock=PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t display_cond=PTHREAD_COND_INITIALIZER;
static uint64_t display_serial;
static struct wsd_hello_reply hello;
#define min(a,b) MIN(a,b)
#define TRACE(...) ((void)0)
#define NtUserGetWindowThread(unused,out) (*(out)=71)
#define GetCurrentProcessId() 71
#define NtUserCallNoParam(id) (++desktopUpdates)
static void guestDisplay(const void *payload, uint32_t n) {
  struct wsd_hdr packet={WSD_EV_DISPLAY,n},*hdr=&packet;
  switch(hdr->type) {
#include "guest.inc"
  default: abort();
  }
}
static WsdClient *desktop;
@implementation WsdClient
- (void)updateAppIcon {}
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra {
  if(type==WSD_EV_APP_DEACTIVATED) { assert(!p && !n && !extra); deactivated++; return; }
  assert(type==WSD_EV_DISPLAY && n==sizeof(self.last) && !extra);
  if (self.dead) return;
  self.displays++; self.last=*(const struct wsd_hello_reply*)p;
  if (self==desktop) guestDisplay(p,n);
}
- (WsdWindow *)win:(uint32_t)slot req:(unsigned)type {return self.windows[@(slot)];}
- (void)wire:(uint32_t)type value:(uint32_t)value {
  struct wsd_window_flag flag={1,value};
  uint32_t size=type==WSD_WINDOW_FOCUS ? sizeof(struct wsd_window) : sizeof(flag);
  [self handle:type data:(const uint8_t *)&flag len:size];
}
- (void)handle:(uint32_t)type data:(const uint8_t *)d len:(uint32_t)n {
  #define NEED(name) assert(n==sizeof(struct name)); const struct name *m=(const void *)d
  switch(type) {
#include "route.inc"
  default: abort();
  }
  #undef NEED
}
@end
static FakeScreen *sc;
static FakeScreen *primary_screen(void) { return sc; }
static NSRect display_frame(FakeScreen *screen) {return screen.frame;}
static BOOL g_retina;
static int g_render_percent;
static uint32_t g_mode_width_px,g_mode_height_px;
static __weak id g_mode_owner;
static struct wsd_hello_reply g_display;
static WsdScale scale_at(NSWindow *,BOOL);
static unsigned hz,work;
static struct wsd_hello_reply display_info(void) {
  reads++;
  WsdScale r=scale_at(nil,YES), base=scale_at(nil,NO);
  NSSize pt=sc.frame.size;
  return (struct wsd_hello_reply){1,9,lround(pt.width*r.x),lround(pt.height*r.y),hz,lround(1000*r.x),0,0,
    lround(pt.width*r.x),lround(pt.height*r.y)-work,lround(pt.width*base.x),lround(pt.height*base.y)};
}
static void fw_schedule_native_modes(void){ scheduled++; }
#include "display.inc"
static void fw_set_display_active(BOOL on){ assert(on); }
static void unminimize_if_none_visible(void){}
static void adjust_levels(BOOL active) {assert(active==NSApp.active);}
#if GAME_FOCUS
static BOOL covered_by_overlay(void) {return NO;}
#endif
#include "deactivate.inc"
@interface FakeDelegate : NSObject @end
@implementation FakeDelegate
#include "activate.inc"
@end
static WsdClient *client(void) {
  WsdClient *c=[WsdClient new]; c.windows=[NSMutableDictionary dictionary]; [g_clients addObject:c]; return c;
}
static WsdWindow *root(WsdClient *client) {
  WsdWindow *w=[WsdWindow new]; w.client=client;w.windowId=1;client.windows[@1]=w;
#if DOCK_PENDING
  w.window=[GameWindow new];
#else
  w.window=[WsdNSWindow new];
#endif
  w.window.delegate=w; w.window.visible=YES;
  w.window.onActiveSpace=YES;w.window.alphaValue=1;w.window.occlusionState=2;w.window.backingScaleFactor=2;
  w.window.frame=NSMakeRect(0,0,1024,768);w.window.screen=[NSObject new];w.layer=[FakeLayer new];return w;
}
static void plane(WsdWindow *w) {
  WsdWindow *p=[WsdWindow new];p.base=w;p.client=w.client;p.isOverlay=YES;p.layer=[FakeLayer new];p.layer.superlayer=w.layer;w.overlay=p;
}
static WsdWindow *reset(void) {
  for(unsigned i=0;i<countJobs;i++) jobs[i]=nil;
  clockNS=countJobs=cooperative=forced=logged=orders=0;control=NULL;
  g_ever_active=g_terminate_pending=g_under_overlay=g_cursor_resigning=NO;g_hide_gen=0;g_focus_wanted=g_last_popup=nil;
#if TRIAL
  finewine_activation_asked=0;
#endif
  NSApp=[FakeApp new];workspace=[FakeWorkspace new];workspace.frontmostApplication=[FakeProcess new];
  g_clients=[NSMutableSet set];desktop=client();WsdWindow *w=root(desktop);NSApp.keyWindow=w.window;
  sc=[FakeScreen new];sc.frame=NSMakeRect(0,0,1600,1000);sc.backingScaleFactor=2;hz=60;work=40;
  g_render_percent=100;g_retina=YES;g_mode_owner=nil;g_mode_width_px=g_mode_height_px=0;
  g_display=(struct wsd_hello_reply){0};reads=scheduled=fits=keeps=resizeFits=desktopUpdates=display_serial=0;
  return w;
}
static void show(uint32_t value){[desktop wire:WSD_WINDOW_SHOW value:value];}
static void focus(void){[desktop wire:WSD_WINDOW_FOCUS value:0];}
static void active(void){NSApp.active=YES;[[FakeDelegate new] applicationDidBecomeActive:nil];}
static void check(const char *label,unsigned wanted) {
  advance(999999999); assert(!forced); advance(1000000000);
  if(forced!=wanted){fprintf(stderr,"FAIL %s expected %u got %u\n",label,wanted,forced);abort();}
  advance(3000000000);assert(forced==wanted);
}
#if DOCK_PENDING
static void pendingTests(void) {
  /* The destination can reverse before WillMiniaturize. Only the restore
   * may consume FOCUS, and its completion starts the one-second clock. */
  WsdWindow *w=reset();show(2);w.clientMiniaturizing=YES;w.clientMinimized=YES;focus();
  assert(w.clientDockPending && !g_focus_wanted && !cooperative);
  w.clientMinimized=NO;focus();focus();
  assert(g_focus_wanted==w && !cooperative && !finewine_activation_asked);
  w.clientMiniaturizing=NO;w.window.clientRestore=YES;
  assert(w.clientDockPending && !w.window.canBecomeKeyWindow);
  advance(400000000);[w windowDidDeminiaturize:nil];
  assert(!w.clientDockPending && !g_focus_wanted && cooperative==1 && finewine_activation_asked);
  advance(1399999999);assert(!forced);advance(1400000000);assert(forced==1);

  w=reset();w.window.clientRestore=YES;show(1);
  assert(g_focus_wanted==w && !cooperative && !orders);[w windowDidDeminiaturize:nil];
  assert(!g_focus_wanted && cooperative==1);
  w=reset();w.window.clientRestore=YES;focus();active();
  assert(g_focus_wanted==w && !orders);[w windowDidDeminiaturize:nil];
  assert(!g_focus_wanted && orders==1 && !cooperative);
  w=reset();active();NSApp.active=NO;w.window.clientRestore=YES;focus();
  [w windowDidDeminiaturize:nil];assert(g_focus_wanted==w && !cooperative);
  active();assert(!g_focus_wanted && !cooperative);
  w=reset();w.window.clientRestore=YES;focus();root(desktop);
  [w windowDidDeminiaturize:nil];assert(!g_focus_wanted && !cooperative);
  w=reset();w.window.clientRestore=YES;focus();w.window.noActivate=YES;
  [w windowDidDeminiaturize:nil];assert(!g_focus_wanted && !cooperative);

  /* A quick re-show cancels the hide even if the Dock finishes between
   * requests. Conversely, an expired hide waits for the Dock, not longer. */
  w=reset();w.window.clientRestore=YES;focus();show(0);
  advance(NSEC_PER_MSEC);[w windowDidDeminiaturize:nil];
  assert(w.window.visible && w.pendingHide && !g_focus_wanted && !cooperative);
  advance(5*NSEC_PER_MSEC);show(2);advance(HIDE_DELAY_NS);
  assert(w.shown && !w.pendingHide);
  w=reset();w.window.clientRestore=YES;show(0);[w windowDidDeminiaturize:nil];
  advance(HIDE_DELAY_NS-1);assert(w.window.visible);
  advance(HIDE_DELAY_NS);assert(!w.window.visible && !w.pendingHide);
  w=reset();w.window.clientRestore=YES;show(0);advance(HIDE_DELAY_NS);
  assert(w.window.visible && w.pendingHide);[w windowDidDeminiaturize:nil];
  assert(!w.window.visible && !w.pendingHide);
  puts("  PASS pending Dock: deferred startup, focus handoff, slot reuse and hide deadlines");
}
#endif
static void activationTests(void) {
  reset();show(1);assert(countJobs==1 && cooperative==1);check("show",TRIAL);assert(logged==1);
  printf("  SHOW(1): cooperative=%u time=999ms:0 1s:%u 3s:%u callbacks=%u logs=%u\n",cooperative,forced,forced,countJobs,logged);
  focus();show(1);advance(5000000000);assert(forced==TRIAL && logged==2);
  reset();show(2);assert(!cooperative);check("showNA",0);assert(logged==1);
  reset();show(2);advance(400000000);focus();assert(cooperative==1);advance(1000000000);assert(logged==1 && !forced);
  advance(1399999999);assert(!forced);advance(1400000000);assert(forced==TRIAL);
  printf("  SHOW(2)+FOCUS@400ms: 1s:0 1.4s:%u\n",forced);
  reset();focus();focus();focus();assert(countJobs==TRIAL);check("focus alone",TRIAL);assert(!logged);
  reset();control="1";show(1);focus();focus();check("repeat",TRIAL);assert(countJobs==1 && logged==1);
  reset();control="0";show(1);focus();check("opt-out",0);assert(cooperative==2 && logged==1);
  reset();show(1);active();NSApp.active=NO;focus();check("switched away",0);assert(g_focus_wanted!=nil && cooperative==1 && logged==1);
  WsdWindow *w=reset();NSApp.keyWindow=nil;plane(w);show(1);check("unique plane",TRIAL);
  w=reset();NSApp.keyWindow=nil;plane(w);plane(root(client()));show(1);check("two planes",0);
  w=reset();NSApp.keyWindow=nil;plane(w);show(1);w.overlay.layer.hidden=YES;check("hidden plane",0);
  w=reset();show(1);w.window.delegate=nil;desktop.windows[@1]=nil;w=nil;check("weak expiry",0);
  w=reset();show(1);root(desktop);check("same slot new generation",0);assert(w!=nil);
  w=reset();show(1);WsdClient *b=client();WsdWindow *other=root(b);[b wire:WSD_WINDOW_SHOW value:1];NSApp.keyWindow=other.window;
  check("another client",0);assert(logged==2 && cooperative==2);
  w=reset();w.window.noActivate=YES;focus();assert(!cooperative);show(1);check("noactivate",0);
  unsigned guards=0;
#define VETO(reason, ...) do {WsdWindow *item=reset();show(1);__VA_ARGS__;check(reason,0);assert(logged==1);++guards;(void)item;} while(0)
  VETO("already active",NSApp.active=YES);
  VETO("hidden",NSApp.hidden=YES);
  VETO("front changed",workspace.frontmostApplication=[FakeProcess new]);
  VETO("unknown front",workspace.frontmostApplication=nil);
  VETO("no key or plane",NSApp.keyWindow=nil);
  VETO("modal",NSApp.modalWindow=[FakeWindow new]);
  VETO("sheet",item.window.attachedSheet=[NSObject new]);
  VETO("overlay",g_under_overlay=YES);
  VETO("ending session",g_terminate_pending=YES);
  VETO("stale window",item.window.delegate=nil);
  VETO("other key",NSApp.keyWindow=[FakeWindow new]);
  VETO("disconnected",item.client.dead=YES);
  VETO("deferred hide",show(0));
  VETO("hide re-show",show(0);item.pendingHide=0);
  VETO("other root",root(client()));
  VETO("owned",item.ownerTarget=(struct fw_surface){.cookie=4});
  VETO("miniaturizing",item.miniaturizing=YES);
  VETO("ordered out",item.minimizedOut=YES);
  VETO("miniaturized",item.window.miniaturized=YES);
  VETO("space",item.window.onActiveSpace=NO);
  VETO("transition",item.transitioning=YES);
  VETO("entering",item.spaceEntering=YES);
  VETO("exiting",item.spaceExiting=YES);
  VETO("occluded",item.window.occlusionState=0);
  VETO("offscreen",item.window.screen=nil);
  VETO("invisible",item.window.visible=NO);
  VETO("transparent",item.window.alphaValue=0);
  VETO("ignored",item.window.ignoresMouseEvents=YES);
  VETO("no activate now",item.window.noActivate=YES);
  VETO("stale child",item.overlayGone=YES);
  VETO("small",item.window.frame=NSMakeRect(0,0,12,12));
  printf("  PASS activation: delayed vetoes=%u; opt-out, weak/slot reuse, switch away, repeated and cross-client requests\n",guards);
}
#if GAME_INPUT
static void inputTests(void) {
  WsdWindow *w=reset();NSApp.active=YES;
  assert(!fw_game_has_key_plane()); /* a GDI view also has a Metal layer */
  plane(w);assert(!fw_game_has_key_plane());
  w.overlay.nPresented=1;assert(fw_game_has_key_plane());
  w.overlay.layer.hidden=YES;assert(!fw_game_has_key_plane());w.overlay.layer.hidden=NO;
  NSApp.modalWindow=w.window;assert(!fw_game_has_key_plane());NSApp.modalWindow=nil;
  w.window.attachedSheet=[NSObject new];assert(!fw_game_has_key_plane());w.window.attachedSheet=nil;
  w.pendingHide=1;assert(!fw_game_has_key_plane());w.pendingHide=0;
  g_under_overlay=YES;assert(!fw_game_has_key_plane());g_under_overlay=NO;
  NSApp.hidden=YES;assert(!fw_game_has_key_plane());NSApp.hidden=NO;
  w.overlay.layer.superlayer=nil;assert(!fw_game_has_key_plane());w.overlay.layer.superlayer=w.layer;
  assert(fw_game_has_key_plane());root(desktop);assert(!fw_game_has_key_plane());
  puts("  PASS input: key GPU plane, GDI, first frame, focus, modal/owned, hiding and retired roots");
}
#endif
#if DOCK_PENDING && GAME_INPUT
static void handoffTests(void) {
  WsdWindow *w=reset(); w.fullscreen=YES; plane(w); w.overlay.nPresented=1;
  NSApp.active=YES; [w windowDidBecomeKey:nil]; assert(focusCount==1);
  NSApp.active=NO; [[FakeDelegate new] applicationDidResignActive:nil]; assert(deactivated==1);
  active(); /* AppKit kept its key. No new didBecomeKey. */
  assert(focusCount==1+GAME_FOCUS);
  GameView *view=[GameView new]; view.ww=w;
  NSEvent *e=[NSEvent new]; e.window=w.window;
  [view button:e which:0 down:YES]; [view button:e which:0 down:NO];
  assert(focusCount==1+GAME_FOCUS && focusAtPress==focusCount && pressCount==2);
  printf("  after deactivation with unchanged key: focus before button=%u\n",focusAtPress-1);
#if GAME_FOCUS
  unsigned guards=0;
  // A replacement plane must prove its first presentation. Do not keep
  // sending FOCUS (which resets the guest's fractional mouse deltas).
  plane(w); active(); assert(focusCount==2); w.overlay.nPresented=1;
  [view button:e which:1 down:YES]; assert(focusAtPress==3);
  for(unsigned i=0;i<30;i++) [view button:e which:0 down:YES];
  assert(focusCount==3 && pressCount==33 && !keyCount);
  w=reset(); w.fullscreen=YES; plane(w); w.overlay.nPresented=1; view.ww=w; e.window=w.window;
  NSApp.active=YES; hit=YES;
#define VETO_PRESS(setup, restore) do { setup; [view button:e which:0 down:YES]; \
    assert(focusCount==3 && !keyCount); restore; guards++; } while(0)
  VETO_PRESS(g_injecting=YES,g_injecting=NO);
  VETO_PRESS(e.modifierFlags=NSEventModifierFlagCommand,e.modifierFlags=0);
  VETO_PRESS(e.window=nil,e.window=w.window);
  VETO_PRESS(focusControl="0",focusControl=NULL);
  VETO_PRESS(w.fullscreen=NO,w.fullscreen=YES);
  VETO_PRESS(NSApp.active=NO,NSApp.active=YES);
  VETO_PRESS(NSApp.hidden=YES,NSApp.hidden=NO);
  VETO_PRESS(NSApp.modalWindow=w.window,NSApp.modalWindow=nil);
  VETO_PRESS(w.window.attachedSheet=[NSObject new],w.window.attachedSheet=nil);
  VETO_PRESS(w.window.childWindows=@[root(client()).window],w.window.childWindows=nil);
  VETO_PRESS(g_under_overlay=YES,g_under_overlay=NO);
  VETO_PRESS(g_terminate_pending=YES,g_terminate_pending=NO);
  VETO_PRESS(g_cursor_menu_depth=1,g_cursor_menu_depth=0);
  VETO_PRESS(g_cursor_resigning=YES,g_cursor_resigning=NO);
  VETO_PRESS(g_cursor_owner=root(client()),g_cursor_owner=nil);
  VETO_PRESS(g_focus_wanted=root(client()),g_focus_wanted=nil);
  VETO_PRESS(w.window.delegate=nil,w.window.delegate=w);
  VETO_PRESS(w.client.windows[@1]=[WsdWindow new],w.client.windows[@1]=w);
  VETO_PRESS(w.client.dead=YES,w.client.dead=NO);
  VETO_PRESS(w.window.onActiveSpace=NO,w.window.onActiveSpace=YES);
  VETO_PRESS(w.spaceEntering=YES,w.spaceEntering=NO);
  VETO_PRESS(w.spaceExiting=YES,w.spaceExiting=NO);
  VETO_PRESS(w.window.ignoresMouseEvents=YES,w.window.ignoresMouseEvents=NO);
  VETO_PRESS(w.miniaturizing=YES,w.miniaturizing=NO);
  VETO_PRESS(w.clientHidden=YES,w.clientHidden=NO);
  VETO_PRESS(w.pendingHide=1,w.pendingHide=0);
  VETO_PRESS(w.stalled=YES,w.stalled=NO);
  VETO_PRESS(NSApp.keyWindow=root(client()).window,NSApp.keyWindow=w.window);
  NSApp.keyWindow=nil; active(); assert(!NSApp.keyWindow && !keyCount);
  VETO_PRESS(hit=NO,hit=YES);
#undef VETO_PRESS
  [view button:e which:0 down:NO]; assert(!keyCount && focusCount==3);
  [view button:e which:0 down:YES]; assert(keyCount==1 && focusAtPress==4 && NSApp.keyWindow==w.window);
  [view button:e which:0 down:YES]; assert(focusCount==4 && !orders && !forced && !cooperative);
  g_under_overlay=YES; NSApp.active=NO; [[FakeDelegate new] applicationDidResignActive:nil];
  assert(deactivated==1); overlay_left(); assert(deactivated>1); active();
  assert(focusCount==5 && keyCount==1);
  printf("  PASS handoff: %u vetoes; replacement, reactivation, physical press ordering and deduplication\n",guards);
#endif
}
#endif
static void displayTests(void) {
  reset();WsdClient *b=client();root(b);
  assert(!update_display(desktop,NO));assert(g_display.display_width_px==3200 && !desktop.displays && !b.displays);
  assert(!update_display(nil,NO));assert(!fits && !scheduled);
  hz=120;active();
  printf("  missed change: activation reads=%u sends=%u (refresh %u -> %u)\n",reads-2,desktop.displays,g_display.max_refresh_hz,hz);
  assert(desktop.displays==RESYNC && b.displays==RESYNC);
  assert(update_display(nil,NO)==!RESYNC);assert(desktop.displays==1 && b.displays==1 && !fits && !scheduled);
  assert(display_serial==1 && desktopUpdates==1 && hello.max_refresh_hz==120);
  assert(!screens_changed());assert(fits==2 && !resizeFits && scheduled==1 && desktop.displays==1);
  work=60;assert(update_display(b,NO));assert(desktop.displays==2 && b.displays==1 && !resizeFits && fits==2);
  set_display_mode(desktop,960,600);assert(g_mode_owner==desktop && g_display.display_width_px==960 && g_display.display_height_px==600);
  assert(g_display.native_width_px==3200 && desktop.displays==3 && b.displays==2 && keeps==2 && resizeFits==2);
  set_display_mode(desktop,960,600);assert(desktop.displays==4 && b.displays==2 && display_serial==4 && desktopUpdates==4);
  assert(keeps==2 && resizeFits==2);
  set_display_mode(nil,0,0);assert(!g_mode_owner && g_display.display_width_px==3200 && g_display.display_height_px==2000 && resizeFits==4);
  assert(desktop.displays==5 && b.displays==3 && keeps==4 && display_serial==5);
  g_render_percent=50;set_display_mode(b,400,250);assert(g_display.display_width_px==640 && g_display.display_height_px==480);
  assert(g_display.native_width_px==1600 && g_display.native_height_px==1000 && g_mode_owner==b);
  set_display_mode(b,3200,2000);assert(!g_mode_owner && g_display.display_width_px==1600 && g_display.display_height_px==1000);
  printf("  PASS display: HELLO, refit, work area, 3200x2000 -> 960x600 -> restore, repeated ACK, 50%% floor, desktop serial=%llu\n",(unsigned long long)display_serial);
}
int main(void){@autoreleasepool{
  activationTests();displayTests();
#if DOCK_PENDING && GAME_INPUT
  handoffTests();
#endif
#if DOCK_PENDING
  pendingTests();
#endif
#if GAME_INPUT
  inputTests();
#endif
  puts("PASS"); } return 0;}
