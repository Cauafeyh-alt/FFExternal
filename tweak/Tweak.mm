// tweak/Tweak.mm — overlay in-process do FreeFire

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/stat.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <stdarg.h>

#include "GameReader.hpp"

static NSString *const kAppGroupID = @"group.com.ollie.ffexternal";
static NSString *const kPlistName  = @"FFExternal.plist";
static NSString *const kFallback   = @"/var/mobile";

static UIWindow *g_overlayWin = nil;
static float g_screenW = 390.0f;
static float g_screenH = 844.0f;
static bool g_wrote_ok = false;
static bool g_logged_empty = false;

extern "C" void oll_screen_size(float& w, float& h) { w = g_screenW; h = g_screenH; }

static void tweakLog(const char* fmt, ...) {
    const char* home = getenv("HOME");
    if (!home) return;
    char path[512];
    snprintf(path, sizeof(path), "%s/Documents/onInject.log", home);
    FILE* f = fopen(path, "a");
    if (f) { 
        fprintf(f, "[Tweak] ");
        va_list args;
        va_start(args, fmt);
        vfprintf(f, fmt, args);
        va_end(args);
        fprintf(f, "\n");
        fflush(f); 
        fclose(f); 
    }
}

static NSString *GroupDir(void) {
    NSURL *url = [[NSFileManager defaultManager]
                  containerURLForSecurityApplicationGroupIdentifier:kAppGroupID];
    if (url) return url.path;
    return kFallback;
}

static void oll_write_ok(void) {
    NSString *paths[2] = {
        [NSString stringWithFormat:@"%@/FFOverlay_ok.txt", GroupDir()],
        [NSString stringWithFormat:@"%@/FFOverlay_ok.txt", kFallback]
    };
    NSString *content = [NSString stringWithFormat:@"FFOverlay carregou+leu\n%@\n", [NSDate date]];
    for (int i = 0; i < 2; ++i) {
        NSError *err = nil;
        BOOL ok = [content writeToFile:paths[i]
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:&err];
        if (ok) chmod([paths[i] UTF8String], 0644);
    }
}

@interface FFOverlayView : UIView
@property (nonatomic, strong) CADisplayLink *link;
@end

@implementation FFOverlayView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO; // Libera o toque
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

    if (snap.empty()) {
        if (!g_logged_empty) {
            tweakLog("HUD: Snapshot VAZIO. Nada pra desenhar.");
            g_logged_empty = true;
        }
        return;
    } else {
        if (g_logged_empty) {
            tweakLog("HUD: Snapshot populado! Desenhando %zu alvos.", snap.size());
            g_logged_empty = false;
        }
    }

    UIFont *font = [UIFont boldSystemFontOfSize:11];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0]
    };

    for (const auto& e : snap) {
        if (!e.visible) continue;

        if (cfg.esp_box) {
            CGFloat h = fabs(e.screen_y - e.head_y);
            if (h < 2.0) continue;
            CGFloat w = h * 0.45;
            CGFloat x = e.head_x - (w / 2.0);
            CGFloat y = e.head_y;

            UIColor *bc = (e.team == 0) ? [UIColor redColor]
                         : (e.team == 1) ? [UIColor cyanColor]
                                         : [UIColor yellowColor];
            CGContextSetStrokeColorWithColor(ctx, bc.CGColor);
            CGContextSetLineWidth(ctx, 1.5);
            CGContextStrokeRect(ctx, CGRectMake(x, y, w, h));
        }
    }
}
@end

@interface FFOverlayVC : UIViewController
@end
@implementation FFOverlayVC
- (void)loadView {
    self.view = [[FFOverlayView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.view.userInteractionEnabled = NO; // Garante que a View não come o toque
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event { return NO; }
@end

static void FFReadSharedConfig(oll::FFConfig& out) {
    NSString *containerPath = [NSString stringWithFormat:@"%@/%@", GroupDir(), kPlistName];
    NSString *fallbackPath = [NSString stringWithFormat:@"%@/%@", kFallback, kPlistName];

    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:containerPath];
    if (!d) d = [NSDictionary dictionaryWithContentsOfFile:fallbackPath];
    if (!d) return;

    if (d[@"esp_box"])        out.esp_box       = [d[@"esp_box"] boolValue];
    if (d[@"aimbot"])         out.aimbot        = [d[@"aimbot"] boolValue];
    if (d[@"aimbot_fov"])     out.aimbot_fov    = [d[@"aimbot_fov"] floatValue];
}

static void FFSyncConfigLoop(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        oll::FFConfig cfg = oll::GameReader::Instance().GetConfig();
        FFReadSharedConfig(cfg);
        oll::GameReader::Instance().SetConfig(cfg);

        if (!g_wrote_ok && oll::GameReader::Instance().HaveTaskPort() && !oll::GameReader::Instance().GetSnapshot().empty()) {
            oll_write_ok();
            g_wrote_ok = true;
        }
        FFSyncConfigLoop();
    });
}

static void oll_boot_overlay(void) {
    CGRect sb = [UIScreen mainScreen].bounds;
    g_screenW = (float)sb.size.width;
    g_screenH = (float)sb.size.height;

    tweakLog("oll_boot_overlay iniciado. Tela: %.0fx%.0f", g_screenW, g_screenH);

    oll::GameReader::Instance().Start();

    UIWindowScene *activeScene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
                activeScene = (UIWindowScene *)s;
                break;
            }
        }
    }

    if (@available(iOS 13.0, *)) {
        if (activeScene) {
            g_overlayWin = [[UIWindow alloc] initWithWindowScene:activeScene];
            g_overlayWin.frame = activeScene.coordinateSpace.bounds;
        } else {
            g_overlayWin = [[UIWindow alloc] initWithFrame:sb];
        }
    } else {
        g_overlayWin = [[UIWindow alloc] initWithFrame:sb];
    }

    g_overlayWin.windowLevel = UIWindowLevelAlert + 1000;
    g_overlayWin.backgroundColor = [UIColor clearColor];
    g_overlayWin.rootViewController = [[FFOverlayVC alloc] init];
    g_overlayWin.userInteractionEnabled = NO; // A JANELA INTEIRA É IGNORADA PELO TOUCH
    g_overlayWin.hidden = NO;
    [g_overlayWin makeKeyAndVisible];

    tweakLog("UIWindow inicializada (userInteraction=NO).");

    FFSyncConfigLoop();
}

__attribute__((constructor))
static void oll_overlay_init(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        oll_boot_overlay();
    });
}