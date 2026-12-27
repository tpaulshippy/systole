// bgpu_ios spike host: UIKit glue for the Blood staticlib.
//
// Deviation from the original design (see README): there are no per-frame
// Blood exports. UIKit lifecycle callbacks arrive on the main thread, so
// applicationDidFinishLaunching creates the window/view, publishes it
// through atomics, and spawns one render thread running the single Blood
// export `bgpu_ios_run`, which blocks in its own loop. Callbacks only
// publish atomic state (view/size/resumed/destroyed); the Blood loop reads
// it through the bgpu_host_* getters below.
//
// View/layer lifetime: the app owns one BGPUView for its whole lifetime
// (there is no UIKit "window destroyed" callback for it). On
// applicationWillTerminate the retained UIView* is parked in
// g_pending_release (and g_view cleared); the Blood loop destroys its
// Metal surface first, then calls bgpu_host_release_pending_layer(),
// which CFReleases the view on the main queue. If the Blood loop has
// already exited, the view is simply leaked at process death — fine for
// a spike (the process is dying anyway).
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdint.h>
#import <stdlib.h>
#import <unistd.h>
#import <math.h>

// The Blood side (src/lib.blood).
extern int32_t bgpu_ios_run(void);
extern int blood_last_trap_code(void);
// Optional runtime-thread registration for staticlib hosts (weak: absent
// symbols simply mean the runtime does not need it on this thread).
extern void blood_thread_enter(void) __attribute__((weak));
extern void blood_thread_leave(void) __attribute__((weak));

static _Atomic uintptr_t g_view;
static _Atomic uintptr_t g_pending_release;
static _Atomic uint32_t g_width;
static _Atomic uint32_t g_height;
static _Atomic uint32_t g_resumed;
static _Atomic uint32_t g_destroyed;

static void check_trap(const char *where) {
    int code = blood_last_trap_code();
    if (code != 0) NSLog(@"[bgpu_ios] %s: blood_last_trap_code=%d", where, code);
}

// Publishes the view's physical pixel size (bounds * scale) and sizes the
// CAMetalLayer to match. Main thread only (called from layoutSubviews and
// from applicationDidFinishLaunching:).
static void publish_size(UIView *view) {
    if (view == nil) return;
    CGFloat scale = view.traitCollection.displayScale;
    if (scale <= 0) scale = UIScreen.mainScreen.scale;
    if (scale <= 0) scale = 1.0;
    CALayer *layer = view.layer;
    if ([layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *metal = (CAMetalLayer *)layer;
        metal.contentsScale = scale;
        metal.drawableSize = CGSizeMake(view.bounds.size.width * scale,
                                        view.bounds.size.height * scale);
    }
    uint32_t w = (uint32_t)lround(view.bounds.size.width * scale);
    uint32_t h = (uint32_t)lround(view.bounds.size.height * scale);
    atomic_store(&g_width, w);
    atomic_store(&g_height, h);
    NSLog(@"[bgpu_ios] view size %u x %u (bounds %.1f x %.1f @%.2fx)",
          (unsigned)w, (unsigned)h,
          (double)view.bounds.size.width, (double)view.bounds.size.height,
          (double)scale);
}

// --- UIView whose backing layer is a CAMetalLayer ---

@interface BGPUView : UIView
@end

@implementation BGPUView

+ (Class)layerClass {
    return [CAMetalLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    publish_size(self);
}

@end

static void *run_thread(void *arg);

// --- AppDelegate (legacy, no scene manifest) ---

@interface AppDelegate : NSObject <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) BGPUView *bgpuView;
@end

@implementation AppDelegate

// SDK 27 splits the legacy launch selectors: the no-options form is now
// `void`, and `application:didFinishLaunchingWithOptions:` is the BOOL
// entry UIKit actually drives. Implement both, funnelled into one guarded
// launch so a runtime that calls both cannot spawn two render threads.
- (void)bgpu_launch {
    static _Atomic uint32_t launched;
    if (atomic_exchange(&launched, 1) != 0) {
        NSLog(@"[bgpu_ios] duplicate launch callback ignored");
        return;
    }
    NSLog(@"[bgpu_ios] applicationDidFinishLaunching");

    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    BGPUView *view = [[BGPUView alloc] initWithFrame:self.window.bounds];
    self.bgpuView = view;
    // iOS 26+ terminates apps whose window has no rootViewController at
    // the end of launch; the BGPUView itself is the controller's view.
    UIViewController *rootController = [[UIViewController alloc] init];
    rootController.view = view;
    self.window.rootViewController = rootController;
    [self.window makeKeyAndVisible];

    // Retain into g_view: the Blood loop owns the surface built on this
    // view's layer and is told (via release_pending_layer) when it may go.
    CFRetain((__bridge CFTypeRef)view);
    atomic_store(&g_view, (uintptr_t)(__bridge void *)view);
    publish_size(view);
    atomic_store(&g_resumed, 1);
    NSLog(@"[bgpu_ios] window/view published %p", (__bridge void *)view);

    // Spawn the detached render thread running the blocking Blood loop.
    pthread_t thread;
    int err = pthread_create(&thread, NULL, run_thread, NULL);
    if (err != 0) {
        NSLog(@"[bgpu_ios] pthread_create failed: %d", err);
        atomic_store(&g_destroyed, 1);
        return;
    }
    pthread_detach(thread);
    NSLog(@"[bgpu_ios] render thread spawned");
}

- (void)applicationDidFinishLaunching:(UIApplication *)application {
    (void)application;
    [self bgpu_launch];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;
    [self bgpu_launch];
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    (void)application;
    atomic_store(&g_resumed, 1);
    NSLog(@"[bgpu_ios] applicationDidBecomeActive (resumed=1)");
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    (void)application;
    atomic_store(&g_resumed, 1);
    NSLog(@"[bgpu_ios] applicationWillEnterForeground (resumed=1)");
}

- (void)applicationWillResignActive:(UIApplication *)application {
    (void)application;
    atomic_store(&g_resumed, 0);
    NSLog(@"[bgpu_ios] applicationWillResignActive (resumed=0)");
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    (void)application;
    atomic_store(&g_resumed, 0);
    NSLog(@"[bgpu_ios] applicationDidEnterBackground (resumed=0)");
}

- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    atomic_store(&g_destroyed, 1);
    atomic_store(&g_resumed, 0);
    // Park the retained view for release by the Blood loop (after its
    // surface teardown); if it already exited, it leaks at process death.
    uintptr_t view = atomic_exchange(&g_view, 0);
    if (view != 0) atomic_store(&g_pending_release, view);
    NSLog(@"[bgpu_ios] applicationWillTerminate (destroyed=1, release pending=%p)", (void *)view);
}

@end

// --- Blood extern service surface (src/lib.blood: IosHost) ---

uint64_t bgpu_host_view(void) { return (uint64_t)atomic_load(&g_view); }

uint32_t bgpu_host_width(void) { return atomic_load(&g_width); }

uint32_t bgpu_host_height(void) { return atomic_load(&g_height); }

uint32_t bgpu_host_resumed(void) { return atomic_load(&g_resumed); }

uint32_t bgpu_host_destroyed(void) { return atomic_load(&g_destroyed); }

uint32_t bgpu_host_sleep_ms(uint32_t ms) {
    usleep((useconds_t)ms * 1000);
    return 0;
}

uint32_t bgpu_host_log_msg(const char *msg) {
    NSLog(@"[bgpu_ios] %s", msg != NULL ? msg : "");
    return 0;
}

uint32_t bgpu_host_release_pending_layer(void) {
    uintptr_t pending = atomic_exchange(&g_pending_release, 0);
    if (pending != 0) {
        void *ptr = (void *)pending;
        // CFRelease on the main queue: the view (and its layer) belong to
        // the main thread, and the Blood loop runs on the render thread.
        dispatch_async(dispatch_get_main_queue(), ^{
            CFRelease((CFTypeRef)ptr);
            NSLog(@"[bgpu_ios] released pending layer/view %p", ptr);
        });
        return 1;
    }
    return 0;
}

// --- Render thread ---

static void *run_thread(void *arg) {
    (void)arg;
    @autoreleasepool {
        NSLog(@"[bgpu_ios] render thread start");
        if (blood_thread_enter != NULL) blood_thread_enter();
        int32_t rc = bgpu_ios_run();
        check_trap("bgpu_ios_run");
        if (blood_thread_leave != NULL) blood_thread_leave();
        NSLog(@"[bgpu_ios] render thread exit rc=%d", (int)rc);
        if (rc < 0) NSLog(@"[bgpu_ios] bgpu_ios_run failed rc=%d", (int)rc);
    }
    return NULL;
}
