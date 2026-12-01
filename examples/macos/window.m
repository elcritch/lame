#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

static NSWindow *window;
static NSImageView *view;

int lameWindowOpen(int width, int height) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app finishLaunching];

        NSRect bounds = NSMakeRect(0, 0, width, height);
        window = [[NSWindow alloc]
            initWithContentRect:bounds
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                      NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered
            defer:NO];
        window.releasedWhenClosed = NO;
        window.title = @"LAME — Wayland framebuffer";

        view = [[NSImageView alloc] initWithFrame:bounds];
        view.imageScaling = NSImageScaleProportionallyUpOrDown;
        view.imageAlignment = NSImageAlignCenter;
        window.contentView = view;
        window.backgroundColor = [NSColor colorWithWhite:0.065 alpha:1.0];
        [window center];
        [window makeKeyAndOrderFront:nil];
        [app activateIgnoringOtherApps:YES];
        return (int)window.windowNumber;
    }
}

int lameWindowEvents(void) {
    @autoreleasepool {
        for (;;) {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event == nil)
                break;
            [NSApp sendEvent:event];
        }
        [NSApp updateWindows];
        return window.visible || window.miniaturized;
    }
}

int lameWindowPresent(const uint32_t *pixels, int width, int height) {
    @autoreleasepool {
        size_t pitch = (size_t)width * sizeof(uint32_t);
        NSData *bytes = [NSData dataWithBytes:pixels length:pitch * (size_t)height];
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes);
        CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGImageRef image = CGImageCreate(width, height, 8, 32, pitch, colors,
            kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst,
            provider, NULL, false, kCGRenderingIntentDefault);
        CGColorSpaceRelease(colors);
        CGDataProviderRelease(provider);
        if (image == NULL)
            return 0;
        view.image = [[NSImage alloc] initWithCGImage:image size:NSMakeSize(width, height)];
        CGImageRelease(image);
        return 1;
    }
}

void lameWindowClose(void) {
    @autoreleasepool {
        [window close];
        window = nil;
        view = nil;
    }
}
