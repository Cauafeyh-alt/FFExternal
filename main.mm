// main.mm — FFExternal.app
// App standalone: configura os switches e escreve no App Group.
// Fallback: /var/mobile (mesmo caminho do Tweak.mm se App Group falhar).
// Config via NSFileManager/NSPathUtilities — sem helpers de ofuscação.
//
// Dual-write: o processo do app TEM o entitlement do App Group e escreve
// no container real. O processo do FreeFire (dylib injetada) NÃO tem o
// entitlement e enxerga containerURLForSecurityApplicationGroupIdentifier
// como nil — cai sempre em /var/mobile. Para os dois processos lerem o
// mesmo estado, o app grava em AMBOS os locais: container (quando existe)
// e /var/mobile. Leitura faz o mesmo — o primeiro arquivo válido ganha.

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

static NSString *const kAppGroupID  = @"group.com.ollie.ffexternal";
static NSString *const kPlistName   = @"FFExternal.plist";
static NSString *const kFallbackDir = @"/var/mobile";

static NSString *const kKeyESP       = @"esp_box";
static NSString *const kKeyAimbot    = @"aimbot";
static NSString *const kKeyAimbotFOV = @"aimbot_fov";

#pragma mark - Helpers de disco

static NSString *GroupDirContainer(void) {
    NSURL *url = [[NSFileManager defaultManager]
                  containerURLForSecurityApplicationGroupIdentifier:kAppGroupID];
    return url ? url.path : nil;
}

// Sempre retorna um diretório gravável. Preferência: container do App Group
// quando existir; senão /var/mobile.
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

static NSString *MarkerPathIn(NSString *dir, NSString *fileName) {
    return [NSString stringWithFormat:@"%@/%@", dir, fileName];
}

static NSMutableDictionary *LoadConfig(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];

    // Tenta primeiro o container do App Group (não-nil só no app), depois o
    // fallback /var/mobile (que é o único caminho que o dylib enxerga).
    NSString *container = GroupDirContainer();
    NSDictionary *d = nil;
    if (container) {
        d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(container)];
    }
    if (!d) {
        d = [NSDictionary dictionaryWithContentsOfFile:PlistPathIn(kFallbackDir)];
    }
    if (d) {
        [m addEntriesFromDictionary:d];
    }

    if (!m[kKeyESP])       m[kKeyESP] = @(NO);
    if (!m[kKeyAimbot])    m[kKeyAimbot] = @(NO);
    if (!m[kKeyAimbotFOV]) m[kKeyAimbotFOV] = @(150.0);
    return m;
}

// Grava em AMBOS os lugares — container (se existir) E /var/mobile.
// Retorna YES se pelo menos uma escrita deu certo.
static BOOL SaveConfig(NSDictionary *d) {
    BOOL any = NO;
    NSString *container = GroupDirContainer();
    if (container) {
        if ([d writeToFile:PlistPathIn(container) atomically:YES]) any = YES;
    }
    if ([d writeToFile:PlistPathIn(kFallbackDir) atomically:YES]) any = YES;
    return any;
}

static void WriteMarker(NSString *fileName) {
    NSString *content = [NSString stringWithFormat:@"%@\n", [NSDate date]];
    NSString *container = GroupDirContainer();
    NSString *targets[2] = { container, kFallbackDir };
    for (int i = 0; i < 2; ++i) {
        NSString *dir = targets[i];
        if (!dir) continue;
        NSString *path = MarkerPathIn(dir, fileName);
        NSError *err = nil;
        BOOL ok = [content writeToFile:path
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:&err];
        if (!ok || err) NSLog(@"[FFExternal] marker write failed (%@): %@", path, err);
        else            NSLog(@"[FFExternal] marker written: %@", path);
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
    [self buttonWithTitle:@"Marcar Overlay ok"  action:@selector(markOverlay) y:y w:w in:scroll]; y += 60;
    [self buttonWithTitle:@"Marcar Probe ok"    action:@selector(markProbe)   y:y w:w in:scroll]; y += 60;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 80)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    [scroll addSubview:self.statusLabel];
    y += 100;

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

- (void)markOverlay {
    WriteMarker(@"FFOverlay_ok.txt");
    [self logStatus:@"Marker Overlay escrito"];
}

- (void)markProbe {
    WriteMarker(@"FFProbe_ok.txt");
    [self logStatus:@"Marker Probe escrito"];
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