// main.mm — FFExternal.app
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#include <time.h>
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern "C" int oll_inject(const char* target_proc, const char* dylib_path);

static NSString *const kAppGroupID  = @"group.com.ollie.ffexternal";
static NSString *const kPlistName   = @"FFExternal.plist";
static NSString *const kFallbackDir = @"/var/mobile";
static NSString *const kKeyESP       = @"esp_box";
static NSString *const kKeyESPLine   = @"esp_line";
static NSString *const kKeyESPName   = @"esp_name";
static NSString *const kKeyESPHealth = @"esp_health";
static NSString *const kKeyAimbot    = @"aimbot";
static NSString *const kKeyAimbotFOV = @"aimbot_fov";
static NSString *const kTargetProc   = @"FreeFire";
static NSString *const kOverlayDylib = @"FFOverlay.dylib";
static NSString *const kProbeDylib   = @"FFOverlay_probe.dylib";
static NSString *const kOverlayMarker     = @"FFOverlay_ok.txt";    // ctor marker
static NSString *const kOverlayDataMarker = @"FFOverlay_data.txt";  // v9.4: snapshot marker
static NSString *const kProbeMarker       = @"FFProbe_ok.txt";

static NSString *GroupDirContainer(void) {
    NSURL *url = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:kAppGroupID];
    return url ? url.path : nil;
}
static NSString *GroupDir(void) {
    NSString *c = GroupDirContainer(); return c ?: kFallbackDir;
}
static NSString *PlistPathIn(NSString *dir) {
    return [NSString stringWithFormat:@"%@/%@", dir, kPlistName];
}
static NSString *PlistPath(void) { return PlistPathIn(GroupDir()); }
static NSString *DylibPathInBundle(NSString *name) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *p = [NSString stringWithFormat:@"%@/%@", bundlePath, name];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    return nil;
}
static NSArray<NSString *> *FindFilesInContainers(NSString *fileName) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *container = GroupDirContainer();
    if (container) {
        NSString *p = [NSString stringWithFormat:@"%@/%@", container, fileName];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) [paths addObject:p];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
    for (NSString *u in uuids) {
        NSString *p = [NSString stringWithFormat:@"%@/%@/Documents/%@", base, u, fileName];
        if ([fm fileExistsAtPath:p]) { [paths addObject:p]; }
    }
    return paths;
}

__attribute__((unused))
static BOOL MarkerExistsAny(NSString *fileName) {
    if ([[NSFileManager defaultManager] fileExistsAtPath:[NSString stringWithFormat:@"%@/%@", kFallbackDir, fileName]]) return YES;
    if ([[NSFileManager defaultManager] fileExistsAtPath:[NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@", fileName]]) return YES;
    return [FindFilesInContainers(fileName) count] > 0;
}
static BOOL MarkerExistsFresh(NSString *fileName, NSDate *sinceDate) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:[NSString stringWithFormat:@"%@/%@", kFallbackDir, fileName]];
    [paths addObject:[NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@", fileName]];
    [paths addObjectsFromArray:FindFilesInContainers(fileName)];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in paths) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (!attrs) continue;
        NSDate *mtime = attrs[NSFileModificationDate];
        if (!mtime) continue;
        if ([mtime timeIntervalSinceDate:sinceDate] >= 0) return YES;
    }
    return NO;
}
static NSString *ReadMarkerAny(NSString *fileName) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:[NSString stringWithFormat:@"%@/%@", kFallbackDir, fileName]];
    [paths addObjectsFromArray:FindFilesInContainers(fileName)];
    for (NSString *p in paths) {
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (s) return s;
    }
    return nil;
}
static NSError* DeleteMarkers(NSString *fileName) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:[NSString stringWithFormat:@"%@/%@", kFallbackDir, fileName]];
    [paths addObject:[NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@", fileName]];
    [paths addObjectsFromArray:FindFilesInContainers(fileName)];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *firstError = nil;
    for (NSString *p in paths) {
        if ([fm fileExistsAtPath:p]) {
            NSError *err = nil;
            if (![fm removeItemAtPath:p error:&err]) { if (!firstError) firstError = err; }
        }
    }
    return firstError;
}
static NSMutableDictionary *LoadConfig(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    NSString *container = GroupDirContainer(); NSDictionary *d = nil;
    if (container) d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(container)];
    if (!d) d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(kFallbackDir)];
    if (d) [m addEntriesFromDictionary:d];
    if (!m[kKeyESP])       m[kKeyESP] = @(NO);
    if (!m[kKeyESPLine])   m[kKeyESPLine] = @(NO);
    if (!m[kKeyESPName])   m[kKeyESPName] = @(NO);
    if (!m[kKeyESPHealth]) m[kKeyESPHealth] = @(NO);
    if (!m[kKeyAimbot])    m[kKeyAimbot] = @(NO);
    if (!m[kKeyAimbotFOV]) m[kKeyAimbotFOV] = @(150.0);
    return m;
}
static BOOL SaveConfig(NSDictionary *d) {
    BOOL any = NO; NSString *container = GroupDirContainer();
    if (container) { if ([d writeToFile:PlistPathIn(container) atomically:YES]) any = YES; }
    if ([d writeToFile:PlistPathIn(kFallbackDir) atomically:YES]) any = YES;
    return any;
}

@interface FFViewController : UIViewController
@property (nonatomic, strong) NSMutableDictionary *config;
@property (nonatomic, strong) UISwitch   *espSwitch;
@property (nonatomic, strong) UISwitch   *lineSwitch;
@property (nonatomic, strong) UISwitch   *nameSwitch;
@property (nonatomic, strong) UISwitch   *healthSwitch;
@property (nonatomic, strong) UISwitch   *aimSwitch;
@property (nonatomic, strong) UISlider   *fovSlider;
@property (nonatomic, strong) UILabel    *fovLabel;
@property (nonatomic, strong) UILabel    *statusLabel;
@property (nonatomic, strong) UIButton   *injectBtn;
@property (nonatomic, strong) UIButton   *probeBtn;
@property (nonatomic, strong) UIButton   *diagBtn;
@property (nonatomic, assign) BOOL        isInjecting;
@end

@implementation FFViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    self.title = @"FFExternal";
    self.config = LoadConfig();
    [self buildUI];
    [self refreshFromConfig];
}
- (void)buildUI {
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:scroll];
    CGFloat y = 40.0; CGFloat w = self.view.bounds.size.width - 40.0;

    self.espSwitch = [self addSwitchRow:@"ESP (caixas)" y:y w:w in:scroll]; y += 50;
    self.lineSwitch = [self addSwitchRow:@"ESP (linhas)" y:y w:w in:scroll]; y += 50;
    self.nameSwitch = [self addSwitchRow:@"ESP (nomes)" y:y w:w in:scroll]; y += 50;
    self.healthSwitch = [self addSwitchRow:@"ESP (vida)" y:y w:w in:scroll]; y += 50;
    self.aimSwitch = [self addSwitchRow:@"Aimbot"       y:y w:w in:scroll]; y += 50;

    self.fovLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 24)];
    self.fovLabel.textColor = [UIColor whiteColor]; [scroll addSubview:self.fovLabel]; y += 28;
    self.fovSlider = [[UISlider alloc] initWithFrame:CGRectMake(20, y, w, 30)];
    self.fovSlider.minimumValue = 30.0; self.fovSlider.maximumValue = 360.0;
    [self.fovSlider addTarget:self action:@selector(fovChanged:) forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:self.fovSlider]; y += 50;

    [self buttonWithTitle:@"Salvar config" action:@selector(saveTapped) y:y w:w in:scroll]; y += 50;
    self.injectBtn = [self buttonWithTitle:@"Injetar Overlay agora" action:@selector(injectOverlayTapped) y:y w:w in:scroll];
    self.injectBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.20 alpha:1.0]; y += 50;
    self.probeBtn = [self buttonWithTitle:@"Injetar Probe agora" action:@selector(injectProbeTapped) y:y w:w in:scroll]; y += 50;
    self.diagBtn = [self buttonWithTitle:@"Rodar Diagnóstico (Device)" action:@selector(runDiagnosticsTapped) y:y w:w in:scroll];
    self.diagBtn.backgroundColor = [UIColor colorWithRed:0.20 green:0.20 blue:0.50 alpha:1.0]; y += 50;

    [self buttonWithTitle:@"Verificar markers (fresco)" action:@selector(checkMarkersTapped) y:y w:w in:scroll]; y += 50;
    [self buttonWithTitle:@"Apagar markers" action:@selector(clearMarkersTapped) y:y w:w in:scroll]; y += 50;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 260)];
    self.statusLabel.numberOfLines = 0; self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:11]; [scroll addSubview:self.statusLabel]; y += 280;

    scroll.contentSize = CGSizeMake(self.view.bounds.size.width, y);
    [self logStatus:[NSString stringWithFormat:@"Plist: %@", PlistPath()]];
}
- (UISwitch *)addSwitchRow:(NSString *)label y:(CGFloat)y w:(CGFloat)w in:(UIScrollView *)scroll {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 90, 40)];
    l.text = label; l.textColor = [UIColor whiteColor]; [scroll addSubview:l];
    UISwitch *s = [[UISwitch alloc] initWithFrame:CGRectMake(20 + w - 70, y + 5, 60, 40)];
    [scroll addSubview:s]; return s;
}
- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action y:(CGFloat)y w:(CGFloat)w in:(UIScrollView *)scroll {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; b.frame = CGRectMake(20, y, w, 44);
    [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1.0]; b.layer.cornerRadius = 8.0;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside]; [scroll addSubview:b]; return b;
}
- (void)refreshFromConfig {
    self.espSwitch.on    = [self.config[kKeyESP] boolValue];
    self.lineSwitch.on   = [self.config[kKeyESPLine] boolValue];
    self.nameSwitch.on   = [self.config[kKeyESPName] boolValue];
    self.healthSwitch.on = [self.config[kKeyESPHealth] boolValue];
    self.aimSwitch.on    = [self.config[kKeyAimbot] boolValue];
    self.fovSlider.value = [self.config[kKeyAimbotFOV] floatValue];
    self.fovLabel.text   = [NSString stringWithFormat:@"Aimbot FOV: %.0f", self.fovSlider.value];
}
- (void)fovChanged:(UISlider *)s { self.fovLabel.text = [NSString stringWithFormat:@"Aimbot FOV: %.0f", s.value]; }
- (void)saveTapped {
    self.config[kKeyESP]       = @(self.espSwitch.on);
    self.config[kKeyESPLine]   = @(self.lineSwitch.on);
    self.config[kKeyESPName]   = @(self.nameSwitch.on);
    self.config[kKeyESPHealth] = @(self.healthSwitch.on);
    self.config[kKeyAimbot]    = @(self.aimSwitch.on);
    self.config[kKeyAimbotFOV] = @(self.fovSlider.value);
    SaveConfig(self.config); [self logStatus:@"Salvo."];
}
- (void)runDiagnosticsTapped {
    if (self.isInjecting) return; self.diagBtn.enabled = NO; [self logStatus:@"Rodando diagnóstico..."];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableString *report = [NSMutableString string];
        [report appendFormat:@"UID: %d\n", (int)getuid()];

        // v9.4: mostra os dois markers separados — ctor e data.
        NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-600];
        BOOL ctorFresh = MarkerExistsFresh(kOverlayMarker, cutoff);
        BOOL dataFresh = MarkerExistsFresh(kOverlayDataMarker, cutoff);
        [report appendFormat:@"\n--- Markers ---\n"];
        [report appendFormat:@"ctor (FFOverlay_ok): %s\n", ctorFresh ? "fresco" : "ausente/velho"];
        [report appendFormat:@"data (FFOverlay_data): %s\n", dataFresh ? "fresco" : "ausente/velho"];
        NSString *dataBody = ReadMarkerAny(kOverlayDataMarker);
        if (dataBody) [report appendFormat:@"data conteudo:\n  %@\n",
                       [dataBody stringByReplacingOccurrencesOfString:@"\n" withString:@"\n  "]];

        [report appendString:@"\n--- onInject.log (FF container) ---\n"];
        NSArray *logs = FindFilesInContainers(@"onInject.log");
        if (logs.count > 0) {
            NSString *logPath = logs[0]; [report appendFormat:@"Path: %@\n", logPath];
            NSString *log = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
            NSArray *lines = [log componentsSeparatedByString:@"\n"];
            NSUInteger start = lines.count > 30 ? lines.count - 30 : 0;
            for (NSUInteger i = start; i < lines.count; ++i) {
                NSString *ln = lines[i]; if (ln.length > 0) [report appendFormat:@"  %@\n", ln];
            }
        } else { [report appendString:@"(log não encontrado nos containers)\n"]; }
        dispatch_async(dispatch_get_main_queue(), ^{ self.diagBtn.enabled = YES; [self logStatus:report]; });
    });
}
- (void)checkMarkersTapped {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-300];
    BOOL ov = MarkerExistsFresh(kOverlayMarker, cutoff);
    BOOL dt = MarkerExistsFresh(kOverlayDataMarker, cutoff);
    BOOL pr = MarkerExistsFresh(kProbeMarker, cutoff);
    [self logStatus:[NSString stringWithFormat:
        @"Overlay ctor (ok): %s\nOverlay data (snapshot): %s\nProbe: %s",
        ov ? "SIM" : "não", dt ? "SIM" : "não", pr ? "SIM" : "não"]];
}
- (void)clearMarkersTapped {
    NSError *e1 = DeleteMarkers(kOverlayMarker);
    NSError *e2 = DeleteMarkers(kOverlayDataMarker);
    NSError *e3 = DeleteMarkers(kProbeMarker);
    if (e1 || e2 || e3) {
        NSMutableString *errMsg = [NSMutableString stringWithString:@"Erro ao apagar markers:\n"];
        if (e1) {
            [errMsg appendFormat:@"Ctor: domain=%@ code=%ld desc=%@\n",
                e1.domain, (long)e1.code, e1.localizedDescription];
            NSLog(@"[FFExternal] clearMarkers CTOR err: %@ userInfo=%@", e1, e1.userInfo);
        }
        if (e2) {
            [errMsg appendFormat:@"Data: domain=%@ code=%ld desc=%@\n",
                e2.domain, (long)e2.code, e2.localizedDescription];
            NSLog(@"[FFExternal] clearMarkers DATA err: %@ userInfo=%@", e2, e2.userInfo);
        }
        if (e3) {
            [errMsg appendFormat:@"Probe: domain=%@ code=%ld desc=%@\n",
                e3.domain, (long)e3.code, e3.localizedDescription];
            NSLog(@"[FFExternal] clearMarkers PROBE err: %@ userInfo=%@", e3, e3.userInfo);
        }
        [self logStatus:errMsg];
    } else {
        [self logStatus:@"Markers apagados com sucesso (ctor + data + probe)."];
    }
}
- (void)logStatus:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{ self.statusLabel.text = msg; NSLog(@"[FFExternal] %@", msg); });
}
- (void)runInjectForDylib:(NSString *)dylibName marker:(NSString *)markerName completion:(void(^)(int ret, NSString *path, BOOL freshMarker))done {
    if (self.isInjecting) { done(-99, @"busy", NO); return; }
    NSString *path = DylibPathInBundle(dylibName);
    if (!path) { done(-1, @"ausente", NO); return; }
    self.isInjecting = YES; self.injectBtn.enabled = NO; self.probeBtn.enabled = NO; self.diagBtn.enabled = NO;

    self.config[kKeyESP]       = @(self.espSwitch.on);
    self.config[kKeyESPLine]   = @(self.lineSwitch.on);
    self.config[kKeyESPName]   = @(self.nameSwitch.on);
    self.config[kKeyESPHealth] = @(self.healthSwitch.on);
    self.config[kKeyAimbot]    = @(self.aimSwitch.on);
    self.config[kKeyAimbotFOV] = @(self.fovSlider.value);

    SaveConfig(self.config); DeleteMarkers(markerName); DeleteMarkers(kOverlayDataMarker); NSDate *t0 = [NSDate date];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int r = oll_inject([kTargetProc UTF8String], [path UTF8String]);
        BOOL fresh = NO;
        if (r == 0) {
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
            while ([deadline timeIntervalSinceNow] > 0) { if (MarkerExistsFresh(markerName, t0)) { fresh = YES; break; } usleep(250000); }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isInjecting = NO; self.injectBtn.enabled = YES; self.probeBtn.enabled = YES; self.diagBtn.enabled = YES;
            done(r, path, fresh);
        });
    });
}
- (void)injectOverlayTapped { [self runInjectForDylib:kOverlayDylib marker:kOverlayMarker completion:^(int ret, NSString *path, BOOL fresh) { [self logStatus:[NSString stringWithFormat:@"Overlay ret=%d ctor_fresco=%s", ret, fresh?"SIM":"não"]]; }]; }
- (void)injectProbeTapped { [self runInjectForDylib:kProbeDylib marker:kProbeMarker completion:^(int ret, NSString *path, BOOL fresh) { [self logStatus:[NSString stringWithFormat:@"Probe ret=%d fresco=%s", ret, fresh?"SIM":"não"]]; }]; }
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    FFViewController *vc = [[FFViewController alloc] init];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:vc];
    [self.window makeKeyAndVisible];
    return YES;
}
@end
int main(int argc, char *argv[]) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); } }