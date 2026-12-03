// main.mm — FFExternal.app
// App standalone: só configura os switches e escreve markers.
// A injeção de verdade agora é feita pelo TrollFools (LC_LOAD_WEAK_DYLIB).

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

static NSString *const kFFBundleID   = @"com.dts.freefireth";
static NSString *const kPlistName    = @"FFExternal.plist";

// chaves do plist
static NSString *const kKeyESP           = @"ESP";
static NSString *const kKeyAimbot        = @"Aimbot";
static NSString *const kKeyAimbotFOV     = @"AimbotFOV";
static NSString *const kKeyInjectedOverlay = @"InjectedOverlay";

#pragma mark - Helpers de disco

static NSString *DocumentsDir(void) {
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
}

// strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63: — método REAL de NSString.
// Já insere a barra. Não passa "Documents/..." no argumento.
static NSString *PlistPath(void) {
    return [DocumentsDir() strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:kPlistName];
}

// Recebe só o nome do arquivo, não o caminho completo.
static NSString *MarkerPath(NSString *fileName) {
    return [DocumentsDir() strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:fileName];
}

static NSMutableDictionary *LoadConfig(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:PlistPath()];
    NSMutableDictionary *m = d ? [d mutableCopy] : [NSMutableDictionary dictionary];
    if (!m[kKeyESP])             m[kKeyESP] = @(NO);
    if (!m[kKeyAimbot])          m[kKeyAimbot] = @(NO);
    if (!m[kKeyAimbotFOV])       m[kKeyAimbotFOV] = @(120.0);
    if (!m[kKeyInjectedOverlay]) m[kKeyInjectedOverlay] = @(NO);
    return m;
}

static BOOL SaveConfig(NSDictionary *d) {
    return [d writeToFile:PlistPath() atomically:YES];
}

static void WriteMarker(NSString *fileName) {
    NSString *path = MarkerPath(fileName);
    NSString *content = [NSString stringWithFormat:@"%@\n", [NSDate date]];
    NSError *err = nil;
    BOOL ok = [content writeToFile:path
                        atomically:YES
                          encoding:NSUTF8StringEncoding
                             error:&err];
    if (!ok || err) {
        NSLog(@"[FFExternal] marker write failed (%@): %@", path, err);
    } else {
        NSLog(@"[FFExternal] marker written: %@", path);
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

    self.espSwitch = [self addSwitchRow:@"ESP (caixas)" y:y w:w in:scroll];
    y += 60;

    self.aimSwitch = [self addSwitchRow:@"Aimbot" y:y w:w in:scroll];
    y += 60;

    self.fovLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 24)];
    self.fovLabel.textColor = [UIColor whiteColor];
    [scroll addSubview:self.fovLabel];
    y += 28;

    self.fovSlider = [[UISlider alloc] initWithFrame:CGRectMake(20, y, w, 30)];
    self.fovSlider.minimumValue = 30.0;
    self.fovSlider.maximumValue = 360.0;
    [self.fovSlider addTarget:self
                       action:@selector(fovChanged:)
             forControlEvents:UIControlEventValueChanged];
    [scroll addSubview:self.fovSlider];
    y += 60;

    [self buttonWithTitle:@"Salvar config" action:@selector(saveTapped) y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Marcar Overlay ok" action:@selector(markOverlay) y:y w:w in:scroll];
    y += 60;

    [self buttonWithTitle:@"Marcar Probe ok" action:@selector(markProbe) y:y w:w in:scroll];
    y += 60;

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y, w, 80)];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    [scroll addSubview:self.statusLabel];
    y += 100;

    scroll.contentSize = CGSizeMake(self.view.bounds.size.width, y);
    [self logStatus:@"Pronto. Configure, salve, abra o FreeFire via TrollFools."];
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

- (UIButton *)buttonWithTitle:(NSString *)title
                       action:(SEL)action
                            y:(CGFloat)y
                            w:(CGFloat)w
                           in:(UIScrollView *)scroll {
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
    self.espSwitch.on        = [self.config[kKeyESP] boolValue];
    self.aimSwitch.on        = [self.config[kKeyAimbot] boolValue];
    self.fovSlider.value     = [self.config[kKeyAimbotFOV] floatValue];
    self.fovLabel.text       = [NSString stringWithFormat:@"Aimbot FOV: %.0f", self.fovSlider.value];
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
        ? [NSString stringWithFormat:@"Salvo em %@", PlistPath()]
        : @"Falha ao salvar plist";
    [self logStatus:msg];
}

- (void)markOverlay {
    self.config[kKeyInjectedOverlay] = @(YES);
    SaveConfig(self.config);
    WriteMarker(@"FFOverlay_ok.txt");
    [self logStatus:@"Marker Overlay escrito em Documents/FFOverlay_ok.txt"];
}

- (void)markProbe {
    WriteMarker(@"FFProbe_ok.txt");
    [self logStatus:@"Marker Probe escrito em Documents/FFProbe_ok.txt"];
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