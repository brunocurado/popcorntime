// Native video: libmpv renders into an OpenGL layer of an NSView the SwiftUI
// player puts under its controls. mpv reads the torrent's HTTP stream directly
// (mkv, HEVC, 10-bit, DTS…) with hardware decoding, and draws the subtitles
// itself, on the frame they belong to.
//
// libmpv is loaded at runtime (dlopen): without it +available answers NO and
// the app says how to install it.
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface PTMpvPlayer : NSObject

/// libmpv (Homebrew's mpv) can be loaded.
+ (BOOL)available;

/// Main thread. nil when libmpv is missing or refuses to start.
- (nullable instancetype)init;

/// The view that shows the picture. Clicks pass through it.
@property(nonatomic, readonly) NSView *view;

/// Open `url` at `start` seconds, paused. Main thread.
- (void)load:(NSString *)url start:(double)start;

/// Thread-safe. Negative on failure.
- (int)setProperty:(NSString *)name to:(NSString *)value;
- (nullable NSString *)getProperty:(NSString *)name;
- (int)command:(NSArray<NSString *> *)args;

/// How many pictures were drawn so far (it must keep growing while a film plays).
@property(nonatomic, readonly) NSInteger framesDrawn;

/// How many pictures were let go undrawn because the window was not on screen
/// (the film keeps its pace all the same).
@property(nonatomic, readonly) NSInteger framesSkipped;

/// Stop mpv and release the video. Main thread; safe to call twice.
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
