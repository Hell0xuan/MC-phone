#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/QuartzCore.h>
#import "SurfaceViewController.h"

#include <dlfcn.h>
#include <os/lock.h>
#include <string.h>
#include "environ.h"
#include "utils.h"

#include "bridge_tbl.h"
#include "osm_bridge.h"
#include "osmesa_internal.h"

static osmesa_library handle;
static os_unfair_lock g_osm_present_lock = OS_UNFAIR_LOCK_INIT;
static IOSurfaceRef g_osm_pending_surface = NULL;
static bool g_osm_present_scheduled = false;

static IOSurfaceRef osm_create_iosurface(uint32_t width, uint32_t height, uint32_t *outBytesPerRow) {
    uint32_t bytesPerRow = (width * 4u + 63u) & ~63u;
    uint32_t allocSize = bytesPerRow * height;
    uint32_t pixelFormat = 'BGRA';

    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(width),
        (id)kIOSurfaceHeight: @(height),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceBytesPerRow: @(bytesPerRow),
        (id)kIOSurfaceAllocSize: @(allocSize),
        (id)kIOSurfacePixelFormat: @(pixelFormat),
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (surface && outBytesPerRow) {
        *outBytesPerRow = (uint32_t)IOSurfaceGetBytesPerRow(surface);
    }
    return surface;
}

static void osm_release_surfaces(osm_render_window_t *win) {
    if (!win) return;

    if (win->back_locked && win->surfaces[win->back_index]) {
        IOSurfaceUnlock(win->surfaces[win->back_index], 0, NULL);
        win->back_locked = false;
    }
    for (int i = 0; i < 2; i++) {
        if (win->surfaces[i]) {
            CFRelease(win->surfaces[i]);
            win->surfaces[i] = NULL;
        }
    }
    win->bytes_per_row = 0;

    os_unfair_lock_lock(&g_osm_present_lock);
    if (g_osm_pending_surface) {
        CFRelease(g_osm_pending_surface);
        g_osm_pending_surface = NULL;
    }
    os_unfair_lock_unlock(&g_osm_present_lock);
}

static void osm_release_copied_buffer(void *info, const void *data, size_t size) {
    free((void *)data);
}

void dlsym_OSMesa() {
    void* dl_handle = dlopen([NSString stringWithFormat:@"@rpath/%s", getenv("RENDERER")].UTF8String, RTLD_GLOBAL);
    NSCAssert(dl_handle, @(dlerror()));
    handle.OSMesaMakeCurrent = dlsym(dl_handle,"OSMesaMakeCurrent");
    handle.OSMesaGetCurrentContext = dlsym(dl_handle,"OSMesaGetCurrentContext");
    handle.OSMesaCreateContext = dlsym(dl_handle, "OSMesaCreateContext");
    handle.OSMesaDestroyContext = dlsym(dl_handle, "OSMesaDestroyContext");
    handle.OSMesaPixelStore = dlsym(dl_handle,"OSMesaPixelStore");
    handle.glGetString = dlsym(dl_handle,"glGetString");
    handle.glClearColor = dlsym(dl_handle, "glClearColor");
    handle.glClear = dlsym(dl_handle,"glClear");
    handle.glFinish = dlsym(dl_handle,"glFinish");
}

bool osm_init() {
    dlsym_OSMesa();
    return true; // no more specific initialization required
}

osm_render_window_t* osm_init_context(osm_render_window_t* share) {
    osm_render_window_t* render_window = calloc(1, sizeof(osm_render_window_t));
    // OSMESA_BGRA matches iOS native 32BGRA IOSurface layout with zero CPU swizzle
    OSMesaContext context = handle.OSMesaCreateContext(OSMESA_BGRA, share ? share->context : NULL);
    if(!context) {
        NSLog(@"OSMBridge: FAILED to create context");
        free(render_window);
        return NULL;
    }
    render_window->context = context;
    return render_window;
}

void osm_apply_current_ll() {
    if (!currentBundle || windowWidth <= 0 || windowHeight <= 0) {
        return;
    }
    osm_render_window_t *win = &currentBundle->osm;
    if (win->width == (uint32_t)windowWidth &&
        win->height == (uint32_t)windowHeight &&
        (win->surfaces[0] != NULL || win->buffer != NULL)) {
        return;
    }

    osm_release_surfaces(win);
    if (win->buffer) {
        free(win->buffer);
        win->buffer = NULL;
    }

    win->width = (uint32_t)windowWidth;
    win->height = (uint32_t)windowHeight;

    uint32_t actualStride = 0;
    win->surfaces[0] = osm_create_iosurface(win->width, win->height, &actualStride);
    win->surfaces[1] = osm_create_iosurface(win->width, win->height, &actualStride);

    if (win->surfaces[0] && win->surfaces[1]) {
        win->back_index = 0;
        IOSurfaceLock(win->surfaces[0], 0, NULL);
        win->back_locked = true;
        win->bytes_per_row = (uint32_t)IOSurfaceGetBytesPerRow(win->surfaces[0]);

        handle.OSMesaMakeCurrent(win->context, IOSurfaceGetBaseAddress(win->surfaces[0]), GL_UNSIGNED_BYTE, win->width, win->height);
        handle.OSMesaPixelStore(OSMESA_ROW_LENGTH, (GLint)(win->bytes_per_row / 4u));
        handle.OSMesaPixelStore(OSMESA_Y_UP, 0);
    } else {
        osm_release_surfaces(win);
        win->buffer = reallocf(win->buffer, (size_t)win->width * (size_t)win->height * 4u);
        handle.OSMesaMakeCurrent(win->context, win->buffer, GL_UNSIGNED_BYTE, win->width, win->height);
        handle.OSMesaPixelStore(OSMESA_ROW_LENGTH, (GLint)win->width);
        handle.OSMesaPixelStore(OSMESA_Y_UP, 0);
    }
}

void osm_make_current(osm_render_window_t* bundle) {
    if(!bundle) {
        if (currentBundle) {
            osm_release_surfaces(&currentBundle->osm);
            free(currentBundle->osm.buffer);
            if (currentBundle->osm.color_space) {
                CGColorSpaceRelease(currentBundle->osm.color_space);
            }
            currentBundle->osm.buffer = NULL;
            currentBundle->osm.color_space = NULL;
            currentBundle->osm.width = currentBundle->osm.height = 0;
            currentBundle = NULL;
        }
        //technically this does nothing as its not possible to unbind a context in OSMesa
        handle.OSMesaMakeCurrent(NULL, NULL, 0, 0, 0);
        return;
    }

    currentBundle = (basic_render_window_t *)bundle;
    if (!currentBundle->osm.color_space) {
        currentBundle->osm.color_space = CGColorSpaceCreateDeviceRGB();
    }
    osm_apply_current_ll();
}

void osm_swap_buffers() {
    if (!currentBundle) {
        return;
    }
    osm_apply_current_ll();
    handle.glFinish(); // this will force osmesa to write the last rendered image into the buffer
    osm_render_window_t *win = &currentBundle->osm;

    if (win->surfaces[0] && win->surfaces[1]) {
        if (win->back_locked) {
            IOSurfaceUnlock(win->surfaces[win->back_index], 0, NULL);
            win->back_locked = false;
        }

        IOSurfaceRef frontSurface = win->surfaces[win->back_index];
        CFRetain(frontSurface);

        // Flip to the other IOSurface for the next frame while CoreAnimation reads frontSurface
        win->back_index ^= 1;
        IOSurfaceRef nextBack = win->surfaces[win->back_index];
        IOSurfaceLock(nextBack, 0, NULL);
        win->back_locked = true;
        uint32_t stride = (uint32_t)IOSurfaceGetBytesPerRow(nextBack);
        win->bytes_per_row = stride;
        handle.OSMesaMakeCurrent(win->context, IOSurfaceGetBaseAddress(nextBack), GL_UNSIGNED_BYTE, win->width, win->height);
        handle.OSMesaPixelStore(OSMESA_ROW_LENGTH, (GLint)(stride / 4u));
        handle.OSMesaPixelStore(OSMESA_Y_UP, 0);

        bool needDispatch = false;
        os_unfair_lock_lock(&g_osm_present_lock);
        if (g_osm_pending_surface) {
            CFRelease(g_osm_pending_surface);
        }
        g_osm_pending_surface = frontSurface;
        if (!g_osm_present_scheduled) {
            g_osm_present_scheduled = true;
            needDispatch = true;
        }
        os_unfair_lock_unlock(&g_osm_present_lock);

        if (needDispatch) {
            dispatch_async(dispatch_get_main_queue(), ^{
                os_unfair_lock_lock(&g_osm_present_lock);
                IOSurfaceRef toPresent = g_osm_pending_surface;
                g_osm_pending_surface = NULL;
                g_osm_present_scheduled = false;
                os_unfair_lock_unlock(&g_osm_present_lock);

                if (toPresent) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    SurfaceViewController.surface.layer.contents = (__bridge id)toPresent;
                    [CATransaction commit];
                    CFRelease(toPresent);
                }
            });
        }
        return;
    }

    if (!win->buffer || win->width == 0 || win->height == 0) {
        return;
    }
    uint32_t w = win->width;
    uint32_t h = win->height;
    size_t bufSize = (size_t)w * (size_t)h * 4u;
    void *copyBuf = malloc(bufSize);
    if (!copyBuf) {
        return;
    }
    memcpy(copyBuf, win->buffer, bufSize);
    CGColorSpaceRef cs = CGColorSpaceRetain(win->color_space);
    dispatch_async(dispatch_get_main_queue(), ^{
        CGDataProviderRef bitmapProvider = CGDataProviderCreateWithData(NULL, copyBuf, bufSize, osm_release_copied_buffer);
        CGImageRef bitmap = CGImageCreate(w, h, 8, 32, 4 * w, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, bitmapProvider, NULL, FALSE, kCGRenderingIntentDefault);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        SurfaceViewController.surface.layer.contents = (__bridge id)bitmap;
        [CATransaction commit];
        CGImageRelease(bitmap);
        CGDataProviderRelease(bitmapProvider);
        CGColorSpaceRelease(cs);
    });
}

void osm_swap_interval(int swapInterval) {
    // Nothing to do here
}

void osm_terminate() {
    if (!currentBundle) {
        return;
    }
    osm_render_window_t *win = &currentBundle->osm;
    osm_release_surfaces(win);
    free(win->buffer);
    win->buffer = NULL;
    if (win->color_space) {
        CGColorSpaceRelease(win->color_space);
        win->color_space = NULL;
    }
    if (win->context && handle.OSMesaDestroyContext) {
        handle.OSMesaDestroyContext(win->context);
        win->context = NULL;
    }
    free(currentBundle);
    currentBundle = NULL;
}

void set_osm_bridge_tbl() {
    br_init = osm_init;
    br_init_context = (br_init_context_t) osm_init_context;
    br_make_current = (br_make_current_t) osm_make_current;
    br_swap_buffers = osm_swap_buffers;
    br_swap_interval = osm_swap_interval;
    br_terminate = osm_terminate;
}
