/* Compile winemac's viewWillDraw, update and flush paths against a context
 * that detects the wrong thread instead of hanging inside AppKit or CGL. */
#import <Cocoa/Cocoa.h>
#include <assert.h>

#define TRACE_(channel) trace
#define trace(...) ((void)0)

static void OnMainThread(dispatch_block_t block)
{
    assert(![NSThread isMainThread] && "waiting for the current run loop");
    dispatch_sync(dispatch_get_main_queue(), block);
}

@interface WineOpenGLContext : NSObject
@property BOOL needsUpdate, needsReattach;
@property (assign) NSView *view, *latentView;
@property unsigned int updates, resets, flushes;
@end

@implementation WineOpenGLContext
- (void)update
{
    assert([NSThread isMainThread]);
    self.updates++;
}
- (void)clearDrawableLeavingSurfaceOnScreen { self.view = nil; }
- (void)resetSurfaceIfBackingSizeChanged
{
    assert(![NSThread isMainThread] && "attaching a pending drawable from viewWillDraw");
    self.resets++;
}
- (void)flushBuffer
{
    assert(![NSThread isMainThread] && self.view && !self.latentView && !self.needsUpdate);
    self.flushes++;
}
@end

#include "gl.inc"

@interface WineContentView : NSView
{
@public
    NSMutableArray *glContexts, *pendingGlContexts;
}
@end
@implementation WineContentView
#include "view.inc"
@end

int main(void)
{
    @autoreleasepool
    {
        WineContentView *view = [[[WineContentView alloc] initWithFrame:NSZeroRect] autorelease];
        WineOpenGLContext *bound = [[[WineOpenGLContext alloc] init] autorelease];
        WineOpenGLContext *latent = [[[WineOpenGLContext alloc] init] autorelease];
        WineOpenGLContext *active = [[[WineOpenGLContext alloc] init] autorelease];
        bound.view = view;
        latent.latentView = view;
        view->glContexts = [NSMutableArray arrayWithObject:active];
        view->pendingGlContexts = [NSMutableArray arrayWithObjects:bound, latent, nil];

        [view viewWillDraw];
        assert(!view->pendingGlContexts.count && view->glContexts.count == 3);
        assert([view->glContexts containsObject:bound] && [view->glContexts containsObject:latent]);
        assert(!active.needsUpdate && bound.needsUpdate && latent.needsUpdate);
        assert(!bound.updates && !latent.view && latent.latentView == view);

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            macdrv_flush_opengl_context(bound);
            macdrv_flush_opengl_context(latent);
            dispatch_async(dispatch_get_main_queue(), ^{
                assert(bound.updates == 1 && bound.resets == 1 && bound.flushes == 1);
                assert(latent.view == view && !latent.updates && latent.resets == 1 && latent.flushes == 1);
                [view viewWillDraw];
                assert(!bound.needsUpdate && !latent.needsUpdate && view->glContexts.count == 3);
                puts("Pending OpenGL contexts updated on the render thread");
                exit(0);
            });
        });
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5, false);
        fputs("Timed out waiting for the render thread\n", stderr);
        return 1;
    }
}
