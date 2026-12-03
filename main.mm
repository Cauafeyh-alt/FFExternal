// main.mm — FFExternal.app
// App standalone: config dos switches, botão de injeção, markers REAIS.
// Config via dual-write (container do App Group + /var/mobile) pra que o
// processo do FreeFire (sem entitlement) leia o mesmo estado.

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
static NSString *const kKeyAimbot    = @"aimbot";
static NSString *const kKeyAimbotFOV = @"aimbot_fov";

static NSString *const kTargetProc   = @"FreeFire";
static NSString *const kOverlayDylib = @"FFOverlay.dylib";
static NSString *const kProbeDylib   = @"FFOverlay_probe.dylib";

static NSString *const kOverlayMarker = @"FFOverlay_ok.txt";
static NSString *const kProbeMarker   = @"FFProbe_ok.txt";

#pragma mark - Helpers de disco

static NSString *GroupDirContainer(void) {
    NSURL *url = [[NSFileManager defaultManager]
                  containerURLForSecurityApplicationGroupIdentifier:kAppGroupID];
    return url ? url.path : nil;
}

static NSString *GroupDir(void) {
    NSString *c = GroupDirContainer();
    return c ?: kFallbackDir;
}

static NSString *PlistPathIn(NSString *dir) {
    return [NSString stringWithFormat:@"%@/%@", dir, kPlistName];
}

static NSString *PlistPath(void) {
    return PlistPathIn(GroupDir());
}

static NSString *DylibPathInBundle(NSString *name) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *p = [NSString stringWithFormat:@"%@/%@", bundlePath, name];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    return nil;
}

static NSArray<NSString *> *MarkerSearchPaths(NSString *fileName) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    NSString *c = GroupDirContainer();
    if (c) {
        [paths addObject:[NSString stringWithFormat:@"%@/%@", c, fileName]];
    }
    [paths addObject:[NSString stringWithFormat:@"%@/%@", kFallbackDir, fileName]];
    [paths addObject:[NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@", fileName]];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
    for (NSString *u in uuids) {
        NSString *p = [NSString stringWithFormat:@"%@/%@/Documents/%@", base, u, fileName];
        if ([fm fileExistsAtPath:p]) {
            [paths addObject:p];
        }
    }

    return paths;
}

static BOOL MarkerExistsAny(NSString *fileName) {
    for (NSString *p in MarkerSearchPaths(fileName)) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return YES;
    }
    return NO;
}

static BOOL MarkerExistsFresh(NSString *fileName, NSDate *sinceDate) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in MarkerSearchPaths(fileName)) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (!attrs) continue;
        NSDate *mtime = attrs[NSFileModificationDate];
        if (!mtime) continue;
        if ([mtime timeIntervalSinceDate:sinceDate] >= 0) return YES;
    }
    return NO;
}

static NSError* DeleteMarkers(NSString *fileName) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *firstError = nil;
    for (NSString *p in MarkerSearchPaths(fileName)) {
        if ([fm fileExistsAtPath:p]) {
            NSError *err = nil;
            if (![fm removeItemAtPath:p error:&err]) {
                if (!firstError) firstError = err;
            }
        }
    }
    return firstError;
}

static NSMutableDictionary *LoadConfig(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    NSString *container = GroupDirContainer();
    NSDictionary *d = nil;
    if (container) {
        d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(container)];
    }
    if (!d) {
        d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(kFallbackDir)];
    }
    if (d) [m addEntriesFromDictionary:d];

    if (!m[kKeyESP])       m[kKeyESP] = @(NO);
    if (!m[kKeyAimbot])    m[kKeyAimbot] = @(NO);
    if (!m[kKeyAimbotFOV]) m[kKeyAimbotFOV] = @(150.0);
    return m;
}

static BOOL SaveConfig(NSDictionary *d) {
    BOOL any = NO;
    NSString *container = GroupDirContainer();
    if (container) {
        if ([d writeToFile:PlistPathIn(container) atomically:YES]) any = YES;
    }
    if ([d writeToFile:PlistPathIn(kFallbackDir) atomically:YES]) any = YES;
    return any;
}

static void WriteManualMarker(NSString *fileName) {
    NSString *content = [NSString stringWithFormat:@"MANUAL (não é prova de carga)\n%@\n", [NSDate date]];
    NSString *container = GroupDirContainer();
    NSString *targets[2] = { container, kFallbackDir };
    for (int i = 0; i < 2; ++i) {
        NSString *dir = targets[i];
        if (!dir) continue;
        NSString *p = [NSString stringWithFormat:@"%@/%@", dir, fileName];
        [content writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

#pragma mark - ViewController

@interface FFViewController : UIViewController
@property (nonatomic, strong) NSMutableDictionary *config;
@property (nonatomic, strong) UISwitch   *espSwitch;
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
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:scroll];

    CGFloat y = 40.0;
    CGFloat w = self.view.bounds.size.width - 40.0;

    UILabel *header = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 30)];
    header.text = @"FreeFire Overlay — Config";
    header.textColor = [UIColor whiteColor];
    header.font = [UIFont boldSystemFontOfSize:20];
    [scroll addSubview:header];
    y += 50;

    self.espSwitch = [self addSwitchRow:@"ESP (caixas)" y:y w:w in:scroll]; y += 60;
    self.aimSwitch = [self addSwitchRow:@"Aimbot"       y:y w:w in:scroll]; y += 60;

    self.fovLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 24)];
    self.fovLabel.textColor = [UIColor whiteColor];
    [scroll addSubview:self.fovLabel];
    y += 28;

    self.fovSlider = [[UISlider alloc] initWithFrame:CGRectMake(20, y, w, 30)];
    self.fovSlider.minimumValue = 30.0;
    self.fovSlider.maximumValue = 360.0;
    [self.fovSlider addTarget:self action:@selector(fovChanged:)
             forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:self.fovSlider];
    y += 60;

    [self buttonWithTitle:@"Salvar config"      action:@selector(saveTapped)  y:y w:w in:scroll]; y += 60;

    self.injectBtn = [self buttonWithTitle:@"Injetar Overlay agora"
                                    action:@selector(injectOverlayTapped)
                                         y:y w:w in:scroll];
    self.injectBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.20 alpha:1.0];
    y += 60;

    self.probeBtn = [self buttonWithTitle:@"Injetar Probe agora"
                                   action:@selector(injectProbeTapped)
                                        y:y w:w in:scroll];
    y += 60;

    self.diagBtn = [self buttonWithTitle:@"Rodar Diagnóstico (Device)"
                                  action:@selector(runDiagnosticsTapped)
                                       y:y w:w in:scroll];
    self.diagBtn.backgroundColor = [UIColor colorWithRed:0.20 green:0.20 blue:0.50 alpha:1.0];
    y += 60;

    [self buttonWithTitle:@"Verificar markers reais (fresco)"
                  action:@selector(checkMarkersTapped)
                       y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Apagar markers"
                  action:@selector(clearMarkersTapped)
                       y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Marcar MANUAL (debug)"
                  action:@selector(manualMarkerTapped)
                       y:y w:w in:scroll];
    y += 60;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 220)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:11];
    [scroll addSubview:self.statusLabel];
    y += 240;

    scroll.contentSize = CGSizeMake(self.view.bounds.size.width, y);
    [self logStatus:[NSString stringWithFormat:@"Plist: %@", PlistPath()]];
}

- (UISwitch *)addSwitchRow:(NSString *)label y:(CGFloat)y w:(CGFloat)w in:(UIScrollView *)scroll {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w - 90, 40)];
    l.text = label;
    l.textColor = [UIColor whiteColor];
    [scroll addSubview:l];

    UISwitch *s = [[UISwitch alloc] initWithFrame:CGRectMake(20 + w - 70, y + 5, 60, 40)];
    [scroll addSubview:s];
    return s;
}

- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action
                            y:(CGFloat)y w:(CGFloat)w in:(UIScrollView *)scroll {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(20, y, w, 44);
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1.0];
    b.layer.cornerRadius = 8.0;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [scroll addSubview:b];
    return b;
}

- (void)refreshFromConfig {
    self.espSwitch.on    = [self.config[kKeyESP] boolValue];
    self.aimSwitch.on    = [self.config[kKeyAimbot] boolValue];
    self.fovSlider.value = [self.config[kKeyAimbotFOV] floatValue];
    self.fovLabel.text   = [NSString stringWithFormat:@"Aimbot FOV: %.0f", self.fovSlider.value];
}

- (void)fovChanged:(UISlider *)s {
    self.fovLabel.text = [NSString stringWithFormat:@"Aimbot FOV: %.0f", s.value];
}

- (void)saveTapped {
    self.config[kKeyESP]       = @(self.espSwitch.on);
    self.config[kKeyAimbot]    = @(self.aimSwitch.on);
    self.config[kKeyAimbotFOV] = @(self.fovSlider.value);
    BOOL ok = SaveConfig(self.config);
    NSString *msg = ok
        ? [NSString stringWithFormat:@"Salvo (container + %@)", kFallbackDir]
        : @"Falha ao salvar plist em ambos os locais";
    [self logStatus:msg];
}

#pragma mark - Injeção real

- (void)runInjectForDylib:(NSString *)dylibName
                    marker:(NSString *)markerName
                completion:(void(^)(int ret, NSString *path, BOOL freshMarker))done {
    if (self.isInjecting) {
        done(-99, @"já existe uma injeção em andamento", NO);
        return;
    }

    NSString *path = DylibPathInBundle(dylibName);
    if (!path) {
        done(-1, [NSString stringWithFormat:@"dylib ausente no bundle: %@", dylibName], NO);
        return;
    }

    self.isInjecting = YES;
    self.injectBtn.enabled = NO;
    self.probeBtn.enabled  = NO;
    self.diagBtn.enabled   = NO;

    self.config[kKeyESP]       = @(self.espSwitch.on);
    self.config[kKeyAimbot]    = @(self.aimSwitch.on);
    self.config[kKeyAimbotFOV] = @(self.fovSlider.value);
    SaveConfig(self.config);

    NSError *delErr = DeleteMarkers(markerName);
    if (delErr) {
        [self logStatus:[NSString stringWithFormat:@"Aviso: falha ao apagar marker antigo: %@", delErr.localizedDescription]];
    }

    NSDate *t0 = [NSDate date];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int r = oll_inject([kTargetProc UTF8String], [path UTF8String]);

        BOOL fresh = NO;
        if (r == 0) {
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
            while ([deadline timeIntervalSinceNow] > 0) {
                if (MarkerExistsFresh(markerName, t0)) { fresh = YES; break; }
                usleep(250000);
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.isInjecting = NO;
            self.injectBtn.enabled = YES;
            self.probeBtn.enabled  = YES;
            self.diagBtn.enabled   = YES;
            done(r, path, fresh);
        });
    });
}

- (void)injectOverlayTapped {
    [self logStatus:@"Injetando FFOverlay.dylib…"];
    __weak FFViewController *weakSelf = self;
    [self runInjectForDylib:kOverlayDylib marker:kOverlayMarker
                completion:^(int ret, NSString *path, BOOL fresh) {
        FFViewController *strongSelf = weakSelf;
        if (!strongSelf) return;

        NSString *tail = [strongSelf describeInjectReturn:ret];
        NSString *msg = [NSString stringWithFormat:
            @"Overlay: ret=%d (%@)\npath=%@" "\nmarker fresco=%s",
            ret, tail, path, fresh ? "SIM" : "não"];
        [strongSelf logStatus:msg];
    }];
}

- (void)injectProbeTapped {
    [self logStatus:@"Injetando FFOverlay_probe.dylib…"];
    __weak FFViewController *weakSelf = self;
    [self runInjectForDylib:kProbeDylib marker:kProbeMarker
                completion:^(int ret, NSString *path, BOOL fresh) {
        FFViewController *strongSelf = weakSelf;
        if (!strongSelf) return;

        NSString *tail = [strongSelf describeInjectReturn:ret];
        NSString *msg = [NSString stringWithFormat:
            @"Probe: ret=%d (%@)\npath=%@" "\nmarker fresco=%s",
            ret, tail, path, fresh ? "SIM" : "não"];
        [strongSelf logStatus:msg];
    }];
}

- (NSString *)describeInjectReturn:(int)ret {
    switch (ret) {
        case  0: return @"OK";
        case -1: return @"args inválidos / pid não achado / path fora do allowlist";
        case -2: return @"task_for_pid falhou (sem entitlement ou proc morto)";
        case -3: return @"símbolo libc não resolvido";
        case -4: case -5: return @"falha ao alocar/escrever path";
        case -6: return @"falha ao alocar result/pthread_slot/args";
        case -7: return @"falha ao escrever args_struct";
        case -8: case -9: return @"falha stack alloc/protect";
        case -10: return @"thread_create_running falhou";
        case -11: case -12: case -13: return @"falha stub alloc/write/protect";
        case -14: return @"timeout dlopen 15s";
        case -15: return @"pthread_create falhou dentro do target";
        case -16: return @"dlopen retornou NULL";
        case -99: return @"injeção concorrente bloqueada";
        default: return @"desconhecido";
    }
}

#pragma mark - Diagnóstico Device

- (void)runDiagnosticsTapped {
    if (self.isInjecting) return;
    self.diagBtn.enabled = NO;
    [self logStatus:@"Rodando diagnóstico (uid, find_pid, task_for_pid, log)..."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableString *report = [NSMutableString string];

        // 1. UID / euid
        uid_t uid = getuid();
        [report appendFormat:@"UID: %d (esperado 501 mobile, 0 root)\n", (int)uid];

        // 2. PID lookup exato (espelha a lógica do injector)
        pid_t selfPid = getpid();
        pid_t target_pid = -1;
        int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
        size_t size = 0;
        if (sysctl(mib, 4, NULL, &size, NULL, 0) == 0) {
            struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
            if (procs && sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
                size_t n = size / sizeof(struct kinfo_proc);
                for (size_t i = 0; i < n; ++i) {
                    const char *nm = procs[i].kp_proc.p_comm;
                    pid_t p = procs[i].kp_proc.p_pid;
                    if (nm && p != selfPid && strcmp(nm, [kTargetProc UTF8String]) == 0) {
                        target_pid = p;
                        break;
                    }
                }
                free(procs);
            }
        }
        [report appendFormat:@"PID (%@): %d\n", kTargetProc, (int)target_pid];

        // 3. task_for_pid test (só se achou o PID)
        if (target_pid > 0) {
            task_t task = MACH_PORT_NULL;
            kern_return_t kr = task_for_pid(mach_task_self(), target_pid, &task);
            [report appendFormat:@"task_for_pid: %d (%@)\n",
                (int)kr,
                (kr == KERN_SUCCESS ? @"OK, entitlement aceito" : @"FALHOU, sem permissão")];
            if (kr == KERN_SUCCESS && task != MACH_PORT_NULL) {
                mach_port_deallocate(mach_task_self(), task);
            }
        } else {
            [report appendString:@"task_for_pid: pulado (PID não encontrado)\n"];
        }

        // 4. onInject.log últimas 15 linhas
        [report appendString:@"\n--- Últimas linhas do onInject.log ---\n"];
        NSString *log = [NSString stringWithContentsOfFile:@"/var/mobile/onInject.log"
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
        if (log.length == 0) {
            [report appendString:@"(vazio ou inacessível)\n"];
        } else {
            NSArray<NSString *> *lines = [log componentsSeparatedByString:@"\n"];
            NSUInteger start = lines.count > 15 ? lines.count - 15 : 0;
            for (NSUInteger i = start; i < lines.count; ++i) {
                NSString *ln = lines[i];
                if (ln.length > 0) [report appendFormat:@"  %@\n", ln];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.diagBtn.enabled = YES;
            [self logStatus:report];
        });
    });
}

- (void)checkMarkersTapped {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-300];
    BOOL ov = MarkerExistsFresh(kOverlayMarker, cutoff);
    BOOL pr = MarkerExistsFresh(kProbeMarker, cutoff);
    BOOL ovAny = MarkerExistsAny(kOverlayMarker);
    BOOL prAny = MarkerExistsAny(kProbeMarker);
    NSString *msg = [NSString stringWithFormat:
        @"Markers (fresco ≤ 5min vs existência):\n"
         "  Overlay: fresco=%s existe=%s\n"
         "  Probe:   fresco=%s existe=%s",
        ov ? "SIM" : "não", ovAny ? "SIM" : "não",
        pr ? "SIM" : "não", prAny ? "SIM" : "não"];
    [self logStatus:msg];
}

- (void)clearMarkersTapped {
    NSError *e1 = DeleteMarkers(kOverlayMarker);
    NSError *e2 = DeleteMarkers(kProbeMarker);
    if (e1 || e2) {
        [self logStatus:@"Aviso: alguns markers não puderam ser apagados (checar permissões)"];
    } else {
        [self logStatus:@"Markers apagados (container, /var/mobile, Prefs, FF container)"];
    }
}

- (void)manualMarkerTapped {
    WriteManualMarker(@"FFOverlay_MANUAL.txt");
    WriteManualMarker(@"FFProbe_MANUAL.txt");
    [self logStatus:@"Markers MANUAL escritos (não contam como prova)"];
}

- (void)logStatus:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.statusLabel.text = msg;
        NSLog(@"[FFExternal] %@", msg);
    });
}

@end

#pragma mark - AppDelegate

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    FFViewController *vc = [[FFViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

@end

#pragma mark - Entry

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}