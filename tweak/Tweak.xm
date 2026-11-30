#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#include "GameReader.hpp"

static UIWindow *g_overlayWin = nil;
static float g_screenW = 390.0f;
static float g_screenH = 844.0f;
extern "C" void oll_screen_size(float& w, float& h) { w = g_screenW; h = g_screenH; }

// ---------------- overlay view ----------------
@interface FFOverlayView : UIView
@property (nonatomic, strong) CADisplayLink *link;
@end

@implementation FFOverlayView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}
- (void)dealloc { [self.link invalidate]; }
- (void)tick:(CADisplayLink *)l { [self setNeedsDisplay]; }
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    oll::FFConfig cfg = oll::GameReader::Instance().GetConfig();
    auto snap = oll::GameReader::Instance().GetSnapshot();

    UIFont *font = [UIFont boldSystemFontOfSize:11];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0]
    };

    for (const auto& e : snap) {
        if (!e.visible) continue;

        if (cfg.esp_box) {
            CGFloat x = e.head_x;
            CGFloat y = e.head_y;
            CGFloat w = e.screen_x - e.head_x;
            CGFloat h = e.screen_y - e.head_y;
            if (w < 2 || h < 2) continue;
            UIColor *bc = (e.team == 0) ? [UIColor redColor]
                         : (e.team == 1) ? [UIColor cyanColor]
                                         : [UIColor yellowColor];
            CGContextSetStrokeColorWithColor(ctx, bc.CGColor);
            CGContextSetLineWidth(ctx, 1.5);
            CGContextStrokeRect(ctx, CGRectMake(x, y, w, h));

            if (cfg.esp_health && e.health >= 0.0f) {
                CGFloat p = MAX(0.0f, MIN(1.0f, e.health / 100.0f));
                CGFloat bw = 3.0, bh = h * p;
                CGFloat bx = x - bw - 2, by = y + (h - bh);
                CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
                CGContextFillRect(ctx, CGRectMake(bx, y, bw, h));
                UIColor *hp = [UIColor colorWithRed:(1.0f-p) green:p blue:0.0 alpha:1.0];
                CGContextSetFillColorWithColor(ctx, hp.CGColor);
                CGContextFillRect(ctx, CGRectMake(bx, by, bw, bh));
            }
        }
        if (cfg.esp_line) {
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithRed:1.0 green:0.0 blue:1.0 alpha:0.8].CGColor);
            CGContextSetLineWidth(ctx, 1.0);
            CGContextMoveToPoint(ctx, e.head_x, e.head_y);
            CGContextAddLineToPoint(ctx, e.screen_x, e.screen_y);
            CGContextStrokePath(ctx);
        }
        if (cfg.esp_name && e.name[0]) {
            NSString *s = [NSString stringWithUTF8String:e.name];
            if (s) [s drawAtPoint:CGPointMake(e.head_x, e.head_y - 14) withAttributes:attrs];
        }
    }
}
@end

// ---------------- VC pass-through ----------------
@interface FFOverlayVC : UIViewController
@end
@implementation FFOverlayVC
- (void)loadView { self.view = [[FFOverlayView alloc] initWithFrame:[UIScreen mainScreen].bounds]; }
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event { return NO; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
@end

// ---------------- sync de config ----------------
static void FFReadSharedConfig(oll::FFConfig& out) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.ollie.ffexternal.config"];
    if (!d) return;
    if ([d objectForKey:@"aimbot"])         out.aimbot       = [d boolForKey:@"aimbot"];
    if ([d objectForKey:@"esp_box"])        out.esp_box      = [d boolForKey:@"esp_box"];
    if ([d objectForKey:@"esp_line"])       out.esp_line     = [d boolForKey:@"esp_line"];
    if ([d objectForKey:@"esp_health"])     out.esp_health   = [d boolForKey:@"esp_health"];
    if ([d objectForKey:@"esp_name"])       out.esp_name     = [d boolForKey:@"esp_name"];
    if ([d objectForKey:@"aimbot_fov"])     out.aimbot_fov   = [d floatForKey:@"aimbot_fov"];
    if ([d objectForKey:@"aimbot_smooth"])  out.aimbot_smooth= [d floatForKey:@"aimbot_smooth"];
}

static void FFSyncConfigLoop(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        oll::FFConfig cfg = oll::GameReader::Instance().GetConfig();
        FFReadSharedConfig(cfg);
        oll::GameReader::Instance().SetConfig(cfg);
        FFSyncConfigLoop();
    });
}

// ---------------- boot da overlay (substitui %hook SpringBoard) ----------------
static void oll_boot_overlay(void) {
    CGRect sb = [UIScreen mainScreen].bounds;
    g_screenW = (float)sb.size.width;
    g_screenH = (float)sb.size.height;

    oll::GameReader::Instance().Start();

    g_overlayWin = [[UIWindow alloc] initWithFrame:sb];
    g_overlayWin.windowLevel = UIWindowLevelAlert + 1000;
    g_overlayWin.backgroundColor = [UIColor clearColor];
    g_overlayWin.rootViewController = [[FFOverlayVC alloc] init];
    g_overlayWin.hidden = NO;
    g_overlayWin.userInteractionEnabled = NO;

    FFSyncConfigLoop();
}

__attribute__((constructor))
static void oll_overlay_init(void) {
    // roda quando a dylib é carregada — funciona em qualquer host
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        oll_boot_overlay();
    });
}