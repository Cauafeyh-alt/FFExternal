// main.mm — FFExternal.app
// App standalone: config dos switches, botão de injeção, markers REAIS.
// Config via dual-write (container do App Group + /var/mobile) pra que o
// processo do FreeFire (sem entitlement) leia o mesmo estado.
//
// Marker "real":
//   - Overlay OK só depois de oll_inject retornar 0 E o dylib ter escrito
//     FFOverlay_ok.txt via própria constructor (Tweak.mm já faz isso).
//   - Probe OK só depois de oll_inject retornar 0 E o probe ter escrito
//     FFProbe_ok.txt via própria constructor (FFProbe.mm já faz isso).
//   - Botões "Marcar manual" continuam existindo mas escrevem num arquivo
//     distinto (MANUAL) pra não gerar falso positivo.

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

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

// Localiza o .app bundle atual e devolve o caminho absoluto do dylib.
// Usa strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63 — API padrão, sem helper de ofuscação.
static NSString *DylibPathInBundle(NSString *name) {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *p = [bundlePath strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:name];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    return nil;
}

// Verifica presença do marker escrito pela PRÓPRIA dylib (constructor).
// Procura nos dois lugares — container do app e /var/mobile — porque o
// dylib roda no processo do FF (só enxerga /var/mobile).
static BOOL MarkerExistsReal(NSString *fileName) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *c = GroupDirContainer();
    if (c) [dirs addObject:c];
    [dirs addObject:kFallbackDir];

    for (NSString *dir in dirs) {
        NSString *p = [NSString stringWithFormat:@"%@/%@", dir, fileName];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return YES;
    }
    return NO;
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

// Escreve um "manual" marker só pra debug do usuário. NÃO conta como
// prova de que overlay/probe carregaram — nome diferente pra isso.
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

    [self buttonWithTitle:@"Injetar Probe agora"
                  action:@selector(injectProbeTapped)
                       y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Verificar markers reais"
                  action:@selector(checkMarkersTapped)
                       y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Marcar MANUAL (debug)"
                  action:@selector(manualMarkerTapped)
                       y:y w:w in:scroll];
    y += 60;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 200)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    [scroll addSubview:self.statusLabel];
    y += 220;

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

- (void)runInjectForDylib:(NSString *)dylibName completion:(void(^)(int ret, NSString *path))done {
    NSString *path = DylibPathInBundle(dylibName);
    if (!path) {
        done(-1, [NSString stringWithFormat:@"dylib ausente no bundle: %@", dylibName]);
        return;
    }

    // Salva config ANTES de injetar — a overlay lê do /var/mobile no boot.
    self.config[kKeyESP]       = @(self.espSwitch.on);
    self.config[kKeyAimbot]    = @(self.aimSwitch.on);
    self.config[kKeyAimbotFOV] = @(self.fovSlider.value);
    SaveConfig(self.config);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int r = oll_inject([kTargetProc UTF8String], [path UTF8String]);
        dispatch_async(dispatch_get_main_queue(), ^{
            done(r, path);
        });
    });
}

- (void)injectOverlayTapped {
    [self logStatus:@"Injetando FFOverlay.dylib…"];
    self.injectBtn.enabled = NO;
    __weak typeof(self) weakSelf = self;
    [self runInjectForDylib:kOverlayDylib completion:^(int ret, NSString *path) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.injectBtn.enabled = YES;

        NSString *tail = [self describeInjectReturn:ret];
        BOOL realOk = MarkerExistsReal(@"FFOverlay_ok.txt");
        NSString *msg = [NSString stringWithFormat:
            @"Overlay: ret=%d (%@)\npath=%@" "\nmarker real=%s",
            ret, tail, path, realOk ? "SIM" : "não"];
        [self logStatus:msg];
    }];
}

- (void)injectProbeTapped {
    [self logStatus:@"Injetando FFOverlay_probe.dylib…"];
    __weak typeof(self) weakSelf = self;
    [self runInjectForDylib:kProbeDylib completion:^(int ret, NSString *path) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        NSString *tail = [self describeInjectReturn:ret];
        BOOL realOk = MarkerExistsReal(@"FFProbe_ok.txt");
        NSString *msg = [NSString stringWithFormat:
            @"Probe: ret=%d (%@)\npath=%@" "\nmarker real=%s",
            ret, tail, path, realOk ? "SIM" : "não"];
        [self logStatus:msg];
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
        default: return @"desconhecido";
    }
}

- (void)checkMarkersTapped {
    BOOL ov = MarkerExistsReal(@"FFOverlay_ok.txt");
    BOOL pr = MarkerExistsReal(@"FFProbe_ok.txt");
    NSString *msg = [NSString stringWithFormat:
        @"Markers REAIS (escritos pela própria dylib):\n"
         "  FFOverlay_ok.txt = %@\n"
         "  FFProbe_ok.txt   = %@",
        ov ? @"SIM" : @"não",
        pr ? @"SIM" : @"não"];
    [self logStatus:msg];
}

- (void)manualMarkerTapped {
    WriteManualMarker(@"FFOverlay_MANUAL.txt");
    WriteManualMarker(@"FFProbe_MANUAL.txt");
    [self logStatus:@"Markers MANUAL escritos — NÃO provam carga de dylib"];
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