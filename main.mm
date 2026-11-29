// main.mm — FFExternal V15.3.3 (UI + Overlay + Definições Globais)
// Target: iOS 15.8.7 (arm64) — Theos application template

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#include "hack.hpp"

#include <mutex>
#include <vector>
#include <atomic>
#include <cstring>
#include <chrono>

// ---------------------------------------------------------------------------
// Definições Globais (o que o linker tava caçando)
// ---------------------------------------------------------------------------

std::mutex g_EspMutex;
std::vector<EspEntity> g_EspEntities;

std::mutex g_PlayerMutex;
std::vector<PlayerData> g_PlayerList;

DebugInfo g_DebugInfo = {};

static Config g_Config;
static std::mutex g_ConfigMutex;

Config GetConfig() {
    std::lock_guard<std::mutex> lk(g_ConfigMutex);
    return g_Config;
}

void UpdateConfig(const Config& cfg) {
    std::lock_guard<std::mutex> lk(g_ConfigMutex);
    g_Config = cfg;
}

// ---------------------------------------------------------------------------
// Overlay — desenha ESP a 60fps via CADisplayLink
// ---------------------------------------------------------------------------

@interface OverlayView : UIView
@property (nonatomic, strong) CADisplayLink *displayLink;
@end

@implementation OverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = NO;
        self.opaque = NO;

        self.displayLink = [CADisplayLink displayLinkWithTarget:self
                                                      selector:@selector(tick:)];
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop]
                               forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)dealloc {
    [self.displayLink invalidate];
}

- (void)tick:(CADisplayLink *)link {
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    Config cfg = GetConfig();
    if (!cfg.esp_box && !cfg.esp_line && !cfg.esp_health && !cfg.esp_name) {
        // mesmo sem ESP ligado, desenha o debug header
    }

    UIFont *font = [UIFont boldSystemFontOfSize:11];
    NSDictionary *textAttrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0]
    };

    std::vector<EspEntity> snapshot;
    {
        std::lock_guard<std::mutex> lk(g_EspMutex);
        snapshot = g_EspEntities;
    }

    for (const auto& e : snapshot) {
        if (!e.is_visible) continue;

        // Caixa (box)
        if (cfg.esp_box) {
            CGFloat x = e.head_x;
            CGFloat y = e.head_y;
            CGFloat w = e.screen_x - e.head_x;
            CGFloat h = e.screen_y - e.head_y;
            if (w < 2 || h < 2) continue;

            UIColor *boxColor;
            if (e.team == 0)       boxColor = [UIColor redColor];
            else if (e.team == 1)  boxColor = [UIColor cyanColor];
            else                   boxColor = [UIColor yellowColor];

            CGContextSetStrokeColorWithColor(ctx, boxColor.CGColor);
            CGContextSetLineWidth(ctx, 1.5);
            CGContextStrokeRect(ctx, CGRectMake(x, y, w, h));

            // HP bar à esquerda
            if (cfg.esp_health && e.health >= 0.0f) {
                CGFloat hpPct = MAX(0.0f, MIN(1.0f, e.health / 100.0f));
                CGFloat barW = 3.0;
                CGFloat barH = h * hpPct;
                CGFloat barX = x - barW - 2;
                CGFloat barY = y + (h - barH);

                CGContextSetFillColorWithColor(ctx, [UIColor blackColor].CGColor);
                CGContextFillRect(ctx, CGRectMake(barX, y, barW, h));

                UIColor *hpColor = [UIColor colorWithRed:(1.0f - hpPct)
                                                   green:hpPct
                                                    blue:0.0
                                                   alpha:1.0];
                CGContextSetFillColorWithColor(ctx, hpColor.CGColor);
                CGContextFillRect(ctx, CGRectMake(barX, barY, barW, barH));
            }
        }

        // Skeleton line (simples: cabeça → base)
        if (cfg.esp_line) {
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithRed:1.0 green:0.0 blue:1.0 alpha:0.8].CGColor);
            CGContextSetLineWidth(ctx, 1.0);
            CGContextMoveToPoint(ctx, e.head_x, e.head_y);
            CGContextAddLineToPoint(ctx, e.screen_x, e.screen_y);
            CGContextStrokePath(ctx);
        }

        // Nome
        if (cfg.esp_name && e.name[0]) {
            NSString *nameStr = [NSString stringWithUTF8String:e.name];
            if (nameStr) {
                [nameStr drawAtPoint:CGPointMake(e.head_x, e.head_y - 14)
                      withAttributes:textAttrs];
            }
        }
    }

    // Debug header — status da sessão
    {
        NSString *status = [NSString stringWithFormat:
            @"MG: 0x%llx | Players: %d | FPS: %.0f | %s",
            g_DebugInfo.matchGame,
            g_DebugInfo.playerCount,
            g_DebugInfo.fps,
            g_DebugInfo.status];

        [status drawAtPoint:CGPointMake(10, 44)
            withAttributes:@{
                NSFontAttributeName: [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular],
                NSForegroundColorAttributeName: [UIColor colorWithWhite:0.9 alpha:0.85]
            }];
    }
}

@end

// ---------------------------------------------------------------------------
// ViewController — painel de switches
// ---------------------------------------------------------------------------

@interface ViewController : UIViewController
@property (nonatomic, strong) OverlayView *overlay;
@property (nonatomic, strong) UILabel *statusLabel;
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1.0];

    // Title
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 60, self.view.bounds.size.width, 30)];
    title.text = @"FFExternal";
    title.textAlignment = NSTextAlignmentCenter;
    title.textColor = [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0];
    title.font = [UIFont boldSystemFontOfSize:24];
    [self.view addSubview:title];

    // Scroll para os switches
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 110,
        self.view.bounds.size.width, self.view.bounds.size.height - 200)];
    [self.view addSubview:scroll];

    CGFloat y = 10;
    CGFloat rowH = 50;
    CGFloat width = self.view.bounds.size.width;

    // Switches
    UISwitch *aimbotSwitch = [self makeSwitchWithLabel:@"Aimbot" y:y width:width];
    [aimbotSwitch addTarget:self action:@selector(onAimbotChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:aimbotSwitch.superview];
    y += rowH;

    UISwitch *boxSwitch = [self makeSwitchWithLabel:@"ESP Box" y:y width:width];
    [boxSwitch addTarget:self action:@selector(onBoxChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:boxSwitch.superview];
    y += rowH;

    UISwitch *lineSwitch = [self makeSwitchWithLabel:@"ESP Line" y:y width:width];
    [lineSwitch addTarget:self action:@selector(onLineChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:lineSwitch.superview];
    y += rowH;

    UISwitch *hpSwitch = [self makeSwitchWithLabel:@"ESP Health" y:y width:width];
    [hpSwitch addTarget:self action:@selector(onHealthChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:hpSwitch.superview];
    y += rowH;

    UISwitch *nameSwitch = [self makeSwitchWithLabel:@"ESP Name" y:y width:width];
    [nameSwitch addTarget:self action:@selector(onNameChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:nameSwitch.superview];
    y += rowH;

    // Sliders
    [self addSliderToScroll:scroll
                      label:@"Aimbot FOV"
                          y:y width:width
                        min:10.0f max:360.0f
                   selector:@selector(onFovChanged:)
                        tag:1001];
    y += rowH;

    [self addSliderToScroll:scroll
                      label:@"Aimbot Smooth"
                          y:y width:width
                        min:1.0f max:10.0f
                   selector:@selector(onSmoothChanged:)
                        tag:1002];
    y += rowH;

    scroll.contentSize = CGSizeMake(width, y + 20);

    // Status label no rodapé
    self.statusLabel = [[UILabel alloc] initWithFrame:
        CGRectMake(10, self.view.bounds.size.height - 70,
                   self.view.bounds.size.width - 20, 60)];
    self.statusLabel.text = @"Aguardando MatchGame...";
    self.statusLabel.numberOfLines = 2;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    [self.view addSubview:self.statusLabel];

    // Inicia overlay em uma window separada (por cima do jogo)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self attachOverlayToKeyWindow];
    });

    // Atualiza status a cada 1s
    [NSTimer scheduledTimerWithTimeInterval:1.0
                                     target:self
                                   selector:@selector(updateStatus)
                                   userInfo:nil
                                    repeats:YES];

    // Inicia as threads do hack
    StartHackThreads();
}

- (UISwitch *)makeSwitchWithLabel:(NSString *)label y:(CGFloat)y width:(CGFloat)width {
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, y, width, 44)];

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, width - 100, 44)];
    lbl.text = label;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:16];
    [row addSubview:lbl];

    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(width - 70, 6, 51, 31)];
    sw.onTintColor = [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0];
    [row addSubview:sw];

    return sw;
}

- (void)addSliderToScroll:(UIScrollView *)scroll
                    label:(NSString *)label
                        y:(CGFloat)y
                      width:(CGFloat)width
                      min:(float)minV
                      max:(float)maxV
                 selector:(SEL)sel
                      tag:(NSInteger)tag {
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, y, width, 60)];

    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, width - 32, 24)];
    lbl.text = label;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:14];
    [row addSubview:lbl];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(16, 28, width - 32, 28)];
    slider.minimumValue = minV;
    slider.maximumValue = maxV;
    slider.value = (minV + maxV) / 2.0f;
    slider.tag = tag;
    slider.minimumTrackTintColor = [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0];
    [slider addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    [row addSubview:slider];

    [scroll addSubview:row];
}

- (void)attachOverlayToKeyWindow {
    UIWindow *keyWindow = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) { keyWindow = w; break; }
                }
            }
            if (keyWindow) break;
        }
    }
    if (!keyWindow) {
        keyWindow = [UIApplication sharedApplication].keyWindow;
    }
    if (!keyWindow) return;

    self.overlay = [[OverlayView alloc] initWithFrame:keyWindow.bounds];
    [keyWindow addSubview:self.overlay];
}

- (void)updateStatus {
    uint64_t mg = GetCachedMatchGame();
    int count = 0;
    {
        std::lock_guard<std::mutex> lk(g_PlayerMutex);
        count = (int)g_PlayerList.size();
    }

    if (mg) {
        self.statusLabel.text = [NSString stringWithFormat:
            @"MatchGame: 0x%llx\nPlayers: %d", mg, count];
        self.statusLabel.textColor = [UIColor colorWithRed:0.0 green:1.0 blue:0.6 alpha:1.0];
    } else {
        self.statusLabel.text = @"Aguardando MatchGame...\n(entre numa partida)";
        self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    }
}

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

- (void)onAimbotChanged:(UISwitch *)sw {
    Config c = GetConfig(); c.aimbot = sw.isOn; UpdateConfig(c);
}
- (void)onBoxChanged:(UISwitch *)sw {
    Config c = GetConfig(); c.esp_box = sw.isOn; UpdateConfig(c);
}
- (void)onLineChanged:(UISwitch *)sw {
    Config c = GetConfig(); c.esp_line = sw.isOn; UpdateConfig(c);
}
- (void)onHealthChanged:(UISwitch *)sw {
    Config c = GetConfig(); c.esp_health = sw.isOn; UpdateConfig(c);
}
- (void)onNameChanged:(UISwitch *)sw {
    Config c = GetConfig(); c.esp_name = sw.isOn; UpdateConfig(c);
}
- (void)onFovChanged:(UISlider *)sl {
    Config c = GetConfig(); c.aimbot_fov = sl.value; UpdateConfig(c);
}
- (void)onSmoothChanged:(UISlider *)sl {
    Config c = GetConfig(); c.aimbot_smooth = sl.value; UpdateConfig(c);
}

@end

// ---------------------------------------------------------------------------
// AppDelegate
// ---------------------------------------------------------------------------

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)app
        didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[ViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

// ---------------------------------------------------------------------------
// main()
// ---------------------------------------------------------------------------

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
