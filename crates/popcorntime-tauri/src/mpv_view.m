// Native video for the player: libmpv renders into an OpenGL layer placed
// BELOW the WKWebView, so the React UI (controls, subtitles) draws on top.
// No conversion: mpv reads the torrent's HTTP stream directly (mkv, HEVC,
// 10-bit, DTS…) with hardware decoding.
//
// libmpv is loaded at runtime (dlopen) so the app still runs without it and
// falls back to the ffmpeg remux. The few mpv types are declared here to avoid
// a build-time dependency on the mpv headers.
#import <Cocoa/Cocoa.h>
#import <OpenGL/gl3.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>

typedef struct mpv_handle mpv_handle;
typedef struct mpv_render_context mpv_render_context;
typedef struct {
  int type;
  void *data;
} mpv_render_param;
typedef struct {
  void *(*get_proc_address)(void *ctx, const char *name);
  void *get_proc_address_ctx;
} mpv_opengl_init_params;
typedef struct {
  int fbo;
  int w;
  int h;
  int internal_format;
} mpv_opengl_fbo;
enum { P_INVALID = 0, P_API_TYPE = 1, P_GL_INIT = 2, P_GL_FBO = 3, P_FLIP_Y = 4, P_BLOCK_FOR_TARGET = 12 };

static mpv_handle *(*m_create)(void);
static int (*m_set_option_string)(mpv_handle *, const char *, const char *);
static int (*m_initialize)(mpv_handle *);
static int (*m_command)(mpv_handle *, const char **);
static char *(*m_get_property_string)(mpv_handle *, const char *);
static int (*m_set_property_string)(mpv_handle *, const char *, const char *);
static void (*m_free)(void *);
static void (*m_terminate_destroy)(mpv_handle *);
static int (*m_render_create)(mpv_render_context **, mpv_handle *, mpv_render_param *);
static int (*m_render_render)(mpv_render_context *, mpv_render_param *);
static void (*m_render_set_update)(mpv_render_context *, void (*)(void *), void *);
static uint64_t (*m_render_update)(mpv_render_context *);
static void (*m_render_free)(mpv_render_context *);
static void (*m_render_report_swap)(mpv_render_context *);

static void *gl_lib;

static int load_libmpv(void) {
  static int state = 0;  // 0 untried, 1 ok, -1 missing
  if (state) return state == 1;
  const char *paths[] = {"/opt/homebrew/lib/libmpv.2.dylib", "/usr/local/lib/libmpv.2.dylib",
                         "libmpv.2.dylib", NULL};
  void *lib = NULL;
  for (int i = 0; paths[i] && !lib; i++) lib = dlopen(paths[i], RTLD_NOW | RTLD_LOCAL);
  gl_lib = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW);
  if (!lib || !gl_lib) {
    state = -1;
    return 0;
  }
#define SYM(var, name)                     \
  *(void **)(&var) = dlsym(lib, name);     \
  if (!var) {                              \
    state = -1;                            \
    return 0;                              \
  }
  SYM(m_create, "mpv_create");
  SYM(m_set_option_string, "mpv_set_option_string");
  SYM(m_initialize, "mpv_initialize");
  SYM(m_command, "mpv_command");
  SYM(m_get_property_string, "mpv_get_property_string");
  SYM(m_set_property_string, "mpv_set_property_string");
  SYM(m_free, "mpv_free");
  SYM(m_terminate_destroy, "mpv_terminate_destroy");
  SYM(m_render_create, "mpv_render_context_create");
  SYM(m_render_render, "mpv_render_context_render");
  SYM(m_render_set_update, "mpv_render_context_set_update_callback");
  SYM(m_render_update, "mpv_render_context_update");
  SYM(m_render_free, "mpv_render_context_free");
  SYM(m_render_report_swap, "mpv_render_context_report_swap");
#undef SYM
  state = 1;
  return 1;
}

static void *get_proc(void *ctx, const char *name) {
  (void)ctx;
  return dlsym(gl_lib, name);
}

@interface PTVideoLayer : CAOpenGLLayer
@property(nonatomic) mpv_handle *mpv;
/// frames are drawn here, never on the main thread: the main thread also
/// runs the web UI, and any hiccup there used to show up as judder
@property(nonatomic, strong) dispatch_queue_t renderQueue;
@property(nonatomic, strong) NSLock *drawLock;
@property(nonatomic) CVDisplayLinkRef link;
@property(nonatomic) mpv_render_context *rc;
@property(nonatomic, copy) NSString *pendingURL;
@property(nonatomic) double pendingStart;
- (void)loadURL:(NSString *)url start:(double)start;
@end

static void on_update(void *ctx) {
  PTVideoLayer *layer = (__bridge PTVideoLayer *)ctx;
  dispatch_async(layer.renderQueue, ^{
    [layer display];
    [CATransaction flush];
  });
}

static CVReturn on_vsync(CVDisplayLinkRef l, const CVTimeStamp *now, const CVTimeStamp *out,
                         CVOptionFlags f, CVOptionFlags *fo, void *ctx) {
  PTVideoLayer *layer = (__bridge PTVideoLayer *)ctx;
  mpv_render_context *rc = layer.rc;
  if (rc) m_render_report_swap(rc);  // tells mpv where the screen's refresh is
  return kCVReturnSuccess;
}

@implementation PTVideoLayer
- (instancetype)init {
  if ((self = [super init])) {
    _renderQueue = dispatch_queue_create("popcorntime.mpv.render", DISPATCH_QUEUE_SERIAL);
    dispatch_set_target_queue(_renderQueue, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    _drawLock = [NSLock new];
  }
  return self;
}

// the render queue and the main thread (resize) can both ask for a frame
- (void)display {
  [self.drawLock lock];
  [super display];
  [self.drawLock unlock];
}

- (CGLPixelFormatObj)copyCGLPixelFormatForDisplayMask:(uint32_t)mask {
  CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile,
                                     (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
                                     kCGLPFADoubleBuffer,
                                     kCGLPFAAccelerated,
                                     kCGLPFAAllowOfflineRenderers,
                                     (CGLPixelFormatAttribute)0};
  CGLPixelFormatObj pf = NULL;
  GLint n = 0;
  CGLChoosePixelFormat(attrs, &pf, &n);
  return pf;
}

- (CGLContextObj)copyCGLContextForPixelFormat:(CGLPixelFormatObj)pf {
  CGLContextObj ctx = [super copyCGLContextForPixelFormat:pf];
  CGLSetCurrentContext(ctx);
  if (!self.rc && self.mpv) {
    mpv_opengl_init_params gl = {get_proc, NULL};
    mpv_render_param params[] = {{P_API_TYPE, (void *)"opengl"}, {P_GL_INIT, &gl}, {P_INVALID, NULL}};
    mpv_render_context *rc = NULL;
    if (m_render_create(&rc, self.mpv, params) >= 0) {
      self.rc = rc;
      m_render_set_update(rc, on_update, (__bridge void *)self);
      // the video output only exists once the render context does
      if (self.pendingURL) {
        NSString *u = self.pendingURL;
        self.pendingURL = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
          [self loadURL:u start:self.pendingStart];
        });
      }
    }
  }
  return ctx;
}

- (BOOL)canDrawInCGLContext:(CGLContextObj)ctx
                pixelFormat:(CGLPixelFormatObj)pf
               forLayerTime:(CFTimeInterval)t
                displayTime:(const CVTimeStamp *)ts {
  return self.rc != NULL;
}

- (void)drawInCGLContext:(CGLContextObj)ctx
             pixelFormat:(CGLPixelFormatObj)pf
            forLayerTime:(CFTimeInterval)t
             displayTime:(const CVTimeStamp *)ts {
  CGLSetCurrentContext(ctx);
  GLint fbo = 0;
  glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &fbo);
  GLint vp[4] = {0, 0, 0, 0};
  glGetIntegerv(GL_VIEWPORT, vp);
  if (self.rc) {
    m_render_update(self.rc);
    mpv_opengl_fbo target = {fbo, vp[2], vp[3], 0};
    int flip = 1, block = 0;  // timing comes from the display link (report_swap), not a sleep
    mpv_render_param params[] = {
        {P_GL_FBO, &target}, {P_FLIP_Y, &flip}, {P_BLOCK_FOR_TARGET, &block}, {P_INVALID, NULL}};
    m_render_render(self.rc, params);
  } else {
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
  }
  [super drawInCGLContext:ctx pixelFormat:pf forLayerTime:t displayTime:ts];
}

- (void)loadURL:(NSString *)url start:(double)start {
  if (!self.rc) {
    self.pendingURL = url;
    self.pendingStart = start;
    [self setNeedsDisplay];  // creates the GL context → render context
    return;
  }
  // per-file option: the resume point applies to this file only
  char opts[48];
  snprintf(opts, sizeof opts, "start=%.3f", start > 0 ? start : 0);
  const char *cmd[] = {"loadfile", url.UTF8String, "replace", "-1", opts, NULL};
  if (m_command(self.mpv, cmd) < 0) {
    // mpv < 0.38: no index argument
    const char *old[] = {"loadfile", url.UTF8String, "replace", opts, NULL};
    m_command(self.mpv, old);
  }
}
@end

@interface PTVideoView : NSView
@property(nonatomic, strong) PTVideoLayer *videoLayer;
@end

@implementation PTVideoView
- (BOOL)isOpaque {
  return YES;
}
- (NSView *)hitTest:(NSPoint)p {
  return nil;  // clicks go to the web UI above
}
- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  self.videoLayer.contentsScale = self.window.backingScaleFactor ?: 2.0;
}
@end

typedef struct {
  mpv_handle *mpv;
  void *view;     // PTVideoView, retained
  void *webview;  // WKWebView (not owned)
} PTMpv;

int pt_mpv_available(void) { return load_libmpv(); }

/// Main thread only. `webview` is the WKWebView*.
void *pt_mpv_attach(void *webview) {
  if (!load_libmpv() || !webview) return NULL;
  WKWebView *wk = (__bridge WKWebView *)webview;
  NSView *parent = wk.superview;
  if (!parent) return NULL;

  mpv_handle *mpv = m_create();
  if (!mpv) return NULL;
  m_set_option_string(mpv, "vo", "libmpv");
  m_set_option_string(mpv, "hwdec", "auto-safe");
  m_set_option_string(mpv, "keep-open", "yes");
  m_set_option_string(mpv, "idle", "yes");
  m_set_option_string(mpv, "force-seekable", "yes");
  m_set_option_string(mpv, "hr-seek", "yes");  // resume on the exact second, not the next keyframe
  m_set_option_string(mpv, "cache", "yes");
  m_set_option_string(mpv, "demuxer-max-bytes", "300MiB");
  m_set_option_string(mpv, "demuxer-readahead-secs", "120");
  m_set_option_string(mpv, "sid", "no");  // subtitles are drawn by the web UI
  m_set_option_string(mpv, "input-default-bindings", "no");
  m_set_option_string(mpv, "input-vo-keyboard", "no");
  m_set_option_string(mpv, "ytdl", "no");
  m_set_option_string(mpv, "terminal", "no");
  m_set_option_string(mpv, "pause", "yes");  // the UI starts it when subtitles are ready
  // frames paced to the screen's refresh (24 fps on 60/100/120 Hz without
  // judder); audio is resampled by <1% to stay in step
  m_set_option_string(mpv, "video-sync", "display-resample");
  NSScreen *screen = wk.window.screen ?: NSScreen.mainScreen;
  if (@available(macOS 12.0, *)) {
    char fps[16];
    snprintf(fps, sizeof fps, "%ld", (long)screen.maximumFramesPerSecond);
    m_set_option_string(mpv, "display-fps-override", fps);
  }
  if (m_initialize(mpv) < 0) {
    m_terminate_destroy(mpv);
    return NULL;
  }

  PTVideoView *view = [[PTVideoView alloc] initWithFrame:parent.bounds];
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  PTVideoLayer *layer = [PTVideoLayer layer];
  layer.mpv = mpv;
  layer.asynchronous = NO;
  layer.needsDisplayOnBoundsChange = YES;
  layer.backgroundColor = NSColor.blackColor.CGColor;
  layer.contentsScale = wk.window.backingScaleFactor ?: 2.0;
  view.videoLayer = layer;
  view.layer = layer;
  view.wantsLayer = YES;
  [parent addSubview:view positioned:NSWindowBelow relativeTo:wk];
  // let the video show through the transparent parts of the page
  [wk setValue:@NO forKey:@"drawsBackground"];
  [layer setNeedsDisplay];
  CVDisplayLinkRef link = NULL;
  if (CVDisplayLinkCreateWithActiveCGDisplays(&link) == kCVReturnSuccess) {
    NSNumber *sid = screen.deviceDescription[@"NSScreenNumber"];
    if (sid) CVDisplayLinkSetCurrentCGDisplay(link, sid.unsignedIntValue);
    CVDisplayLinkSetOutputCallback(link, on_vsync, (__bridge void *)layer);
    CVDisplayLinkStart(link);
    layer.link = link;
  }

  PTMpv *h = calloc(1, sizeof(PTMpv));
  h->mpv = mpv;
  h->view = (__bridge_retained void *)view;
  h->webview = webview;
  return h;
}

/// Main thread only.
void pt_mpv_load(void *handle, const char *url, double start) {
  PTMpv *h = handle;
  if (!h || !url) return;
  PTVideoView *view = (__bridge PTVideoView *)h->view;
  [view.videoLayer loadURL:[NSString stringWithUTF8String:url] start:start];
}

/// Main thread only.
void pt_mpv_detach(void *handle) {
  PTMpv *h = handle;
  if (!h) return;
  PTVideoView *view = (__bridge_transfer PTVideoView *)h->view;
  PTVideoLayer *layer = view.videoLayer;
  if (layer.link) {
    CVDisplayLinkStop(layer.link);
    CVDisplayLinkRelease(layer.link);
    layer.link = NULL;
  }
  if (layer.rc) {
    m_render_set_update(layer.rc, NULL, NULL);
    dispatch_sync(layer.renderQueue, ^{});  // let a frame in flight finish
    [layer.drawLock lock];
    m_render_free(layer.rc);
    layer.rc = NULL;
    [layer.drawLock unlock];
  }
  layer.mpv = NULL;
  [view removeFromSuperview];
  WKWebView *wk = (__bridge WKWebView *)h->webview;
  [wk setValue:@YES forKey:@"drawsBackground"];
  m_terminate_destroy(h->mpv);
  free(h);
}

// Thread-safe (libmpv client API).
int pt_mpv_command(void *handle, const char **args) {
  PTMpv *h = handle;
  return h ? m_command(h->mpv, args) : -1;
}

int pt_mpv_set(void *handle, const char *name, const char *value) {
  PTMpv *h = handle;
  return h ? m_set_property_string(h->mpv, name, value) : -1;
}

/// Returns a string to free with pt_mpv_free, or NULL.
char *pt_mpv_get(void *handle, const char *name) {
  PTMpv *h = handle;
  return h ? m_get_property_string(h->mpv, name) : NULL;
}

void pt_mpv_free(char *s) {
  if (s) m_free(s);
}
