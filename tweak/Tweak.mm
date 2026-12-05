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
static NSString *const kCtorMarker = @"FFOverlay_ok.txt";
static NSString *const kDataMarker = @"FFOverlay_data.txt";

static UIWindow *g_overlayWin = nil;
static float g_screenW = 390.0f;
static float g_screenH = 844.0f;
static bool g_wrote_ctor_marker = false;
static bool g_wrote_data_marker = false;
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
    NSURL *url = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:kAppGroupID];
    if (url) return url.path;
    return kFallback;
}

// v9.5: writeMarker retorna BOOL. true só se ALGUM dos dois paths
// gravou. Antes, g_wrote_* era true mesmo com os dois writes falhando,
// e o diagnóstico mentia.
static BOOL writeMarker(NSString *name, NSString *body) {
    NSString *paths[2] = {
        [NSString stringWithFormat:@"%@/%@", GroupDir(), name],
        [NSString stringWithFormat:@"%@/%@", kFallback, name]
    };
    NSData *data = [[body stringByAppendingFormat:@"\n%@\n", [NSDate date]]
                    dataUsingEncoding:NSUTF8StringEncoding];
    BOOL any_ok = NO;
    for (int i = 0; i < 2; ++i) {
        NSError *err = nil;
        BOOL ok = [data writeToFile:paths[i] options:NSDataWritingAtomic error:&err];
        if (ok) { chmod([paths[i] UTF8String], 0644); any_ok = YES; }
        else tweakLog("marker write falhou em %s: %s",
                      [paths[i] UTF8String], err ? err.localizedDescription.UTF8String : "?");
    }
    return any_ok;
}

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
            CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:1.0 green:0.0 blue:1.0 alpha:0.8].CGColor);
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

@interface FFOverlayVC : UIViewController
@end
@implementation FFOverlayVC
- (void)loadView {
    self.view = [[FFOverlayView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.view.userInteractionEnabled = NO;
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
    if (d[@"esp_line"])       out.esp_line      = [d[@"esp_line"] boolValue];
    if (d[@"esp_health"])     out.esp_health    = [d[@"esp_health"] boolValue];
    if (d[@"esp_name"])       out.esp_name      = [d[@"esp_name"] boolValue];
    if (d[@"aimbot"])         out.aimbot        = [d[@"aimbot"] boolValue];
    if (d[@"aimbot_fov"])     out.aimbot_fov    = [d[@"aimbot_fov"] floatValue];
    if (d[@"aimbot_smooth"])  out.aimbot_smooth = [d[@"aimbot_smooth"] floatValue];
}

static void FFSyncConfigLoop(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        oll::FFConfig cfg = oll::GameReader::Instance().GetConfig();
        FFReadSharedConfig(cfg);
        oll::GameReader::Instance().SetConfig(cfg);

        if (!g_wrote_data_marker && oll::GameReader::Instance().HaveTaskPort()) {
            auto snap = oll::GameReader::Instance().GetSnapshot();
            if (!snap.empty()) {
                NSString *body = [NSString stringWithFormat:
                    @"FFOverlay data OK\npid=%d\nuid=%d\nplayers=%zu\nmg=0x%llx",
                    (int)getpid(), (int)getuid(), snap.size(),
                    (unsigned long long)oll::GameReader::Instance().MatchGameAddr()];
                // v9.5: só marca g_wrote_data_marker se write realmente
                // ocorreu. Se falhar, tenta de novo no próximo tick (o
                // marker pode falhar por race com o path sandbox).
                if (writeMarker(kDataMarker, body)) {
                    g_wrote_data_marker = true;
                    tweakLog("marker DATA escrito (players=%zu)", snap.size());
                } else {
                    tweakLog("marker DATA write FALHOU — retry próximo tick");
                }
            }
        }

        FFSyncConfigLoop();
    });
}

// v9.4: oll_boot_overlay já roda na main queue (dispatch_after em
// oll_overlay_init). Pode usar UIKit à vontade aqui.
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
    g_overlayWin.userInteractionEnabled = NO;
    g_overlayWin.hidden = NO;
    [g_overlayWin makeKeyAndVisible];

    tweakLog("UIWindow inicializada (userInteraction=NO).");

    FFSyncConfigLoop();
}

__attribute__((constructor))
static void oll_overlay_init(void) {
    // v9.4: NADA de UIKit aqui. O ctor roda na thread aux do injector,
    // não na main. [UIScreen mainScreen] sai do ctor; só fica em
    // oll_boot_overlay (main queue).
    // v9.5: writeMarker retorna BOOL — g_wrote_ctor_marker só true se
    // algum path gravou.
    @autoreleasepool {
        const char *home = getenv("HOME");
        NSString *body = [NSString stringWithFormat:
            @"FFOverlay ctor OK\npid=%d\nuid=%d\nhome=%s",
            (int)getpid(), (int)getuid(),
            home ? home : "(null)"];
        if (writeMarker(kCtorMarker, body)) {
            g_wrote_ctor_marker = true;
        } else {
            tweakLog("marker CTOR write FALHOU — dylib carregou mas marker ausente");
        }
    }
    tweakLog("oll_overlay_init ctor entrou (pid=%d, uid=%d)", (int)getpid(), (int)getuid());

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        oll_boot_overlay();
    });
}