#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <errno.h>

extern "C" int oll_inject(const char* target_proc, const char* dylib_path);

static const char* kConfigPath     = "/var/mobile/FFExternal.plist";
static const char* kTargetProc     = "FreeFire";
static const char* kTapLog         = "/var/mobile/onInject.log";
static const char* kOverlayOkPrefs = "/var/mobile/Library/Preferences/FFOverlay_ok.txt";
static const char* kOverlayOkRoot  = "/var/mobile/FFOverlay_ok.txt";
static const char* kProbeOkPrefs   = "/var/mobile/Library/Preferences/FFProbe_ok.txt";
static const char* kProbeOkRoot    = "/var/mobile/FFProbe_ok.txt";
static const char* kFFBundleID     = "com.dts.freefireth";

static NSString *S(const char *c) { return c ? [NSString stringWithUTF8String:c] : @""; }

static void tapLog(const char *msg) {
    FILE *f = fopen(kTapLog, "a");
    if (!f) return;
    fprintf(f, "%s\n", msg ? msg : "(null)");
    fflush(f);
    fclose(f);
}

static NSString *findFFContainer(void) {
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString*> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
    for (NSString *u in uuids) {
        NSString *dir  = [NSString stringWithFormat:@"%@/%@", base, u];
        NSString *meta = [NSString stringWithFormat:@"%@/.com.apple.mobile_container_manager.metadata.plist", dir];
        NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:meta];
        if (!m) continue;
        NSString *ident = m[@"MCMMetadataIdentifier"];
        if ([ident isEqualToString:S(kFFBundleID)]) {
            return dir;
        }
    }
    return nil;
}

static NSArray<NSString *> *configPaths(void) {
    NSMutableArray *arr = [NSMutableArray array];
    [arr addObject:S(kConfigPath)];
    NSString *ffDir = findFFContainer();
    if (ffDir) {
        [arr addObject:[NSString stringWithFormat:@"%@/Documents/FFExternal.plist", ffDir]];
    }
    return arr;
}

static void clearOverlayMarkers(void) {
    unlink(kOverlayOkPrefs);
    unlink(kOverlayOkRoot);

    @autoreleasepool {
        NSString *base = @"/var/mobile/Containers/Data/Application";
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString*> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
        for (NSString *u in uuids) {
            NSString *dir  = [NSString stringWithFormat:@"%@/%@", base, u];
            NSString *meta = [NSString stringWithFormat:@"%@/.com.apple.mobile_container_manager.metadata.plist", dir];
            NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:meta];
            if (!m) continue;
            if (![m[@"MCMMetadataIdentifier"] isEqualToString:S(kFFBundleID)]) continue;
            NSString *mk = [dir stringByAppendingPathComponent:@"Documents/FFOverlay_ok.txt"];
            [fm removeItemAtPath:mk error:nil];
        }
    }
}

static void clearProbeMarkers(void) {
    unlink(kProbeOkPrefs);
    unlink(kProbeOkRoot);

    @autoreleasepool {
        NSString *base = @"/var/mobile/Containers/Data/Application";
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString*> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
        for (NSString *u in uuids) {
            NSString *dir  = [NSString stringWithFormat:@"%@/%@", base, u];
            NSString *meta = [NSString stringWithFormat:@"%@/.com.apple.mobile_container_manager.metadata.plist", dir];
            NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:meta];
            if (!m) continue;
            if (![m[@"MCMMetadataIdentifier"] isEqualToString:S(kFFBundleID)]) continue;
            NSString *mk = [dir stringByAppendingPathComponent:@"Documents/FFProbe_ok.txt"];
            [fm removeItemAtPath:mk error:nil];
        }
    }
}

static BOOL overlayExists(void) {
    if (access(kOverlayOkPrefs, F_OK) == 0) return YES;
    if (access(kOverlayOkRoot,  F_OK) == 0) return YES;

    NSString *ffDir = findFFContainer();
    if (ffDir) {
        NSString *probe = [NSString stringWithFormat:@"%@/Documents/FFOverlay_ok.txt", ffDir];
        if (access([probe UTF8String], F_OK) == 0) {
            NSString *dest = S(kOverlayOkRoot);
            [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
            [[NSFileManager defaultManager] copyItemAtPath:probe toPath:dest error:nil];
            chmod(kOverlayOkRoot, 0644);
            tapLog("overlay: marcador copiado pra /var/mobile/");
            return YES;
        }
    }
    return NO;
}

static BOOL probeExists(void) {
    if (access(kProbeOkPrefs, F_OK) == 0) return YES;
    if (access(kProbeOkRoot,  F_OK) == 0) return YES;
    NSString *ffDir = findFFContainer();
    if (ffDir) {
        NSString *probe = [NSString stringWithFormat:@"%@/Documents/FFProbe_ok.txt", ffDir];
        if (access([probe UTF8String], F_OK) == 0) return YES;
    }
    return NO;
}

static NSString *copyDylibToFF(NSString *resourceName, NSString **errOut) {
    NSString *ffDir = findFFContainer();
    if (!ffDir) {
        if (errOut) *errOut = @"container do Free Fire não achado";
        return nil;
    }

    NSString *tmpDir   = [NSString stringWithFormat:@"%@/tmp", ffDir];
    NSString *destPath = [NSString stringWithFormat:@"%@/%@.dylib", tmpDir, resourceName];

    [[NSFileManager defaultManager] createDirectoryAtPath:tmpDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    NSString *src = [[NSBundle mainBundle] pathForResource:resourceName ofType:@"dylib"];
    if (!src) {
        if (errOut) *errOut = [NSString stringWithFormat:@"bundle sem %@.dylib", resourceName];
        return nil;
    }

    [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil];
    NSError *cpErr = nil;
    if (![[NSFileManager defaultManager] copyItemAtPath:src toPath:destPath error:&cpErr]) {
        if (errOut) *errOut = [NSString stringWithFormat:@"cópia falhou: %@", cpErr.localizedDescription];
        return nil;
    }
    chmod([destPath UTF8String], 0755);
    return destPath;
}

static NSString *describeInjectResult(int r, BOOL loaded) {
    if (loaded) return @"OVERLAY CARREGOU!";
    switch (r) {
        case 0:  return @"inject retornou 0 mas marcador não apareceu (dlopen talvez em loop)";
        case -1: return @"FALHOU: args inválidos ou pid não achado";
        case -2: return @"FALHOU: task_for_pid negou (checar entitlement task_for_pid-allow)";
        case -3: return @"FALHOU: símbolo não resolvido (dlopen/pthread_create/pthread_exit/usleep)";
        case -4: return @"FALHOU: mach_vm_allocate(path)";
        case -5: return @"FALHOU: mach_vm_write(path)";
        case -6: return @"FALHOU: mach_vm_allocate(result_slot/pthread_t_slot/args)";
        case -7: return @"FALHOU: mach_vm_write(args)";
        case -8: return @"FALHOU: mach_vm_allocate(stack)";
        case -9: return @"FALHOU: mach_vm_protect(stack)";
        case -10:return @"FALHOU: thread_create_running recusou (PAC/W^X — ver log kr)";
        case -11:return @"FALHOU: mach_vm_allocate(stub_remote)";
        case -12:return @"FALHOU: mach_vm_write(stub_remote)";
        case -13:return @"FALHOU: mach_vm_protect R|X falhou (W^X do alvo)";
        case -14:return @"FALHOU: timeout 15s (thread aux travada)";
        case -15:return @"FALHOU: pthread_create dentro do alvo";
        case -16:return @"FALHOU: dlopen devolveu NULL (dylib não assinada ou arch)";
        default: return [NSString stringWithFormat:@"FALHOU: oll_inject = %d", r];
    }
}

@interface OllViewController : UIViewController
@property (nonatomic, strong) UISwitch *swAimbot, *swEspBox, *swEspLine, *swEspHealth, *swEspName;
@property (nonatomic, strong) UISlider *slFov, *slSmooth;
@property (nonatomic, strong) UILabel *lbFovVal, *lbSmoothVal, *lbStatus;
@property (nonatomic, strong) UIButton *btnInject, *btnProbe;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, assign) BOOL operationRunning;
@end

@implementation OllViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    tapLog("--- app abriu, viewDidLoad rodou ---");
    self.operationRunning = NO;
    self.view.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    self.title = @"FFExternal";

    self.scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.scroll.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:self.scroll.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:self.scroll.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:self.scroll.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor constant:-40],
    ]];

    self.swAimbot    = [self makeSwitchRow:@"Aimbot"        inStack:stack];
    self.slFov       = [self makeSliderRow:@"Aimbot FOV"    inStack:stack min:10 max:360 value:150];
    self.lbFovVal    = [self lastValueLabelForSlider:self.slFov];
    self.slSmooth    = [self makeSliderRow:@"Aimbot Smooth" inStack:stack min:1  max:20  value:2];
    self.lbSmoothVal = [self lastValueLabelForSlider:self.slSmooth];
    self.swEspBox    = [self makeSwitchRow:@"ESP Box"       inStack:stack];
    self.swEspLine   = [self makeSwitchRow:@"ESP Line"      inStack:stack];
    self.swEspHealth = [self makeSwitchRow:@"ESP Health"    inStack:stack];
    self.swEspName   = [self makeSwitchRow:@"ESP Name (needs offset)" inStack:stack];

    self.btnInject = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.btnInject setTitle:@"INJETAR OVERLAY" forState:UIControlStateNormal];
    [self.btnInject setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.btnInject.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    self.btnInject.backgroundColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.35 alpha:1.0];
    self.btnInject.layer.cornerRadius = 10;
    self.btnInject.translatesAutoresizingMaskIntoConstraints = NO;
    [self.btnInject.heightAnchor constraintEqualToConstant:56].active = YES;
    [self.btnInject addTarget:self action:@selector(onInject) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.btnInject];

    self.btnProbe = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.btnProbe setTitle:@"INJETAR PROBE (diagnóstico)" forState:UIControlStateNormal];
    [self.btnProbe setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.btnProbe.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    self.btnProbe.backgroundColor = [UIColor colorWithRed:0.20 green:0.45 blue:0.75 alpha:1.0];
    self.btnProbe.layer.cornerRadius = 10;
    self.btnProbe.translatesAutoresizingMaskIntoConstraints = NO;
    [self.btnProbe.heightAnchor constraintEqualToConstant:48].active = YES;
    [self.btnProbe addTarget:self action:@selector(onProbe) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.btnProbe];

    self.lbStatus = [[UILabel alloc] init];
    self.lbStatus.numberOfLines = 0;
    self.lbStatus.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.lbStatus.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.lbStatus.text = @"status: aguardando";
    [stack addArrangedSubview:self.lbStatus];

    [self loadConfig];
    [self hookControls];
}

- (UISwitch *)makeSwitchRow:(NSString *)title inStack:(UIStackView *)stack {
    UIView *row = [[UIView alloc] init];
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:16];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:lbl];
    [row addSubview:sw];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:36],
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];
    [stack addArrangedSubview:row];
    return sw;
}

- (UISlider *)makeSliderRow:(NSString *)title inStack:(UIStackView *)stack
                        min:(float)mn max:(float)mx value:(float)v {
    UIView *row = [[UIView alloc] init];
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.textColor = [UIColor whiteColor];
    lbl.font = [UIFont systemFontOfSize:16];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *val = [[UILabel alloc] init];
    val.text = [NSString stringWithFormat:@"%.0f", v];
    val.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    val.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    val.tag = 0xFEED;
    val.textAlignment = NSTextAlignmentRight;
    val.translatesAutoresizingMaskIntoConstraints = NO;
    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = mn; sl.maximumValue = mx; sl.value = v;
    sl.translatesAutoresizingMaskIntoConstraints = NO;
    [sl addTarget:self action:@selector(onSliderChange:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:lbl]; [row addSubview:val]; [row addSubview:sl];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:64],
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [lbl.topAnchor constraintEqualToAnchor:row.topAnchor],
        [val.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [val.centerYAnchor constraintEqualToAnchor:lbl.centerYAnchor],
        [val.widthAnchor constraintEqualToConstant:60],
        [sl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [sl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [sl.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    [stack addArrangedSubview:row];
    return sl;
}

- (UILabel *)lastValueLabelForSlider:(UISlider *)sl {
    UIView *row = sl.superview;
    for (UIView *v in row.subviews) if (v.tag == 0xFEED) return (UILabel *)v;
    return nil;
}

- (void)onSliderChange:(UISlider *)sl {
    UIView *row = sl.superview;
    for (UIView *v in row.subviews) {
        if (v.tag == 0xFEED) {
            ((UILabel *)v).text = [NSString stringWithFormat:@"%.0f", sl.value];
            break;
        }
    }
    [self saveConfig];
}

- (void)hookControls {
    for (UISwitch *sw in @[self.swAimbot, self.swEspBox, self.swEspLine, self.swEspHealth, self.swEspName]) {
        [sw addTarget:self action:@selector(onToggle) forControlEvents:UIControlEventValueChanged];
    }
}

- (void)onToggle { [self saveConfig]; }

- (void)loadConfig {
    for (NSString *p in configPaths()) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (!d) continue;
        self.swAimbot.on    = [d[@"aimbot"]     boolValue];
        self.swEspBox.on    = [d[@"esp_box"]    boolValue];
        self.swEspLine.on   = [d[@"esp_line"]   boolValue];
        self.swEspHealth.on = [d[@"esp_health"] boolValue];
        self.swEspName.on   = [d[@"esp_name"]   boolValue];
        if (d[@"aimbot_fov"])    self.slFov.value    = [d[@"aimbot_fov"]    floatValue];
        if (d[@"aimbot_smooth"]) self.slSmooth.value = [d[@"aimbot_smooth"] floatValue];
        self.lbFovVal.text    = [NSString stringWithFormat:@"%.0f", self.slFov.value];
        self.lbSmoothVal.text = [NSString stringWithFormat:@"%.0f", self.slSmooth.value];
        return;
    }
}

- (BOOL)saveConfig {
    NSDictionary *d = @{
        @"aimbot":        @(self.swAimbot.on),
        @"esp_box":       @(self.swEspBox.on),
        @"esp_line":      @(self.swEspLine.on),
        @"esp_health":    @(self.swEspHealth.on),
        @"esp_name":      @(self.swEspName.on),
        @"aimbot_fov":    @(self.slFov.value),
        @"aimbot_smooth": @(self.slSmooth.value),
    };
    BOOL ok = NO;
    for (NSString *p in configPaths()) {
        if ([d writeToFile:p atomically:YES]) ok = YES;
    }
    return ok;
}

- (NSString *)readInjectLog {
    NSString *content = [NSString stringWithContentsOfFile:S(kTapLog) encoding:NSUTF8StringEncoding error:nil];
    if (!content) return @"(log vazio)";
    NSArray *lines = [content componentsSeparatedByString:@"\n"];
    NSUInteger count = lines.count;
    NSUInteger start = count > 10 ? count - 10 : 0;
    NSMutableString *last = [NSMutableString string];
    for (NSUInteger i = start; i < count; i++) {
        if ([lines[i] length] > 0) [last appendFormat:@"%@\n", lines[i]];
    }
    return last;
}

// Inicia uma operação: desabilita os dois botões e marca operationRunning.
// Se já estiver rodando, retorna NO — o caller deve abortar.
- (BOOL)beginOperation {
    if (self.operationRunning) return NO;
    self.operationRunning = YES;
    self.btnInject.enabled = NO;
    self.btnProbe.enabled = NO;
    return YES;
}

// Finaliza uma operação: reativa os botões e limpa o flag.
- (void)endOperation {
    self.operationRunning = NO;
    self.btnInject.enabled = YES;
    self.btnProbe.enabled = YES;
}

- (void)onInject {
    if (![self beginOperation]) {
        tapLog("onInject: ignorado (operação em andamento)");
        return;
    }
    tapLog("onInject: handler disparou");
    clearOverlayMarkers();
    [self setStatus:@"copiando dylib pro container do FF..."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSString *err = nil;
            NSString *destPath = copyDylibToFF(@"FFOverlay", &err);
            if (!destPath) {
                [self setStatus:[NSString stringWithFormat:@"ERRO: %@", err ?: @"desconhecido"]];
                return;
            }

            [self setStatus:@"dylib no container do FF. Injetando..."];
            tapLog([[NSString stringWithFormat:@"main: dylib copiada pra %@", destPath] UTF8String]);

            int r = oll_inject(kTargetProc, [destPath UTF8String]);

            BOOL loaded = NO;
            for (int i = 0; i < 50; ++i) {
                if (overlayExists()) { loaded = YES; break; }
                usleep(100000);
            }

            NSString *final = describeInjectResult(r, loaded);
            NSString *logs = [self readInjectLog];
            NSString *output = [NSString stringWithFormat:@"%@\n\n--- LOG ---\n%@", final, logs];
            [self setStatus:output];
        } @finally {
            [self endOperation];
        }
    });
}

- (void)onProbe {
    if (![self beginOperation]) {
        tapLog("onProbe: ignorado (operação em andamento)");
        return;
    }
    tapLog("onProbe: handler disparou");
    clearProbeMarkers();
    [self setStatus:@"copiando probe pro container do FF..."];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSString *err = nil;
            NSString *destPath = copyDylibToFF(@"FFOverlay_probe", &err);
            if (!destPath) {
                [self setStatus:[NSString stringWithFormat:@"ERRO: %@", err ?: @"desconhecido"]];
                return;
            }

            [self setStatus:@"probe no container. Injetando..."];
            tapLog([[NSString stringWithFormat:@"main: probe copiado pra %@", destPath] UTF8String]);

            int r = oll_inject(kTargetProc, [destPath UTF8String]);

            BOOL loaded = NO;
            for (int i = 0; i < 50; ++i) {
                if (probeExists()) { loaded = YES; break; }
                usleep(100000);
            }

            NSString *final = describeInjectResult(r, loaded);
            NSString *logs = [self readInjectLog];
            NSString *output = [NSString stringWithFormat:@"PROBE: %@\n\n--- LOG ---\n%@", final, logs];
            [self setStatus:output];
        } @finally {
            [self endOperation];
        }
    });
}

// setStatus só atualiza o texto — NÃO mexe nos botões.
// Quem controla o estado dos botões é beginOperation/endOperation.
- (void)setStatus:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.lbStatus.text = text;
    });
}

@end

@interface OllAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation OllAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    tapLog("--- didFinishLaunching ---");
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[OllViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([OllAppDelegate class]));
    }
}