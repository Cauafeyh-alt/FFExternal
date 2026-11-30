#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <sys/fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <errno.h>

extern "C" int oll_inject(const char* target_proc, const char* dylib_path);

static const char* kConfigPath = "/var/mobile/FFExternal.plist";
static const char* kDylibDest  = "/var/mobile/FFOverlay.dylib";
static const char* kTargetProc = "FreeFire";
static const char* kTapLog     = "/var/mobile/onInject.log";

static NSString *S(const char *c) { return c ? [NSString stringWithUTF8String:c] : @""; }

// log síncrono, com flush — sobrevive a crash
static void tapLog(const char *msg) {
    FILE *f = fopen(kTapLog, "a");
    if (!f) return;
    fprintf(f, "%s\n", msg ? msg : "(null)");
    fflush(f);
    fclose(f);
}

static int localDylibPreflightCheck(const char *path, char *errbuf, size_t errlen) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        snprintf(errbuf, errlen, "open falhou: %s", strerror(errno));
        return -1;
    }
    uint32_t magic = 0;
    size_t got = 0;
    uint8_t *p = (uint8_t *)&magic;
    while (got < sizeof(magic)) {
        ssize_t n = read(fd, p + got, sizeof(magic) - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            snprintf(errbuf, errlen, "read falhou: %s", strerror(e));
            return -2;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    if (got < sizeof(magic)) {
        snprintf(errbuf, errlen, "header incompleto: %zu/%zu bytes (arquivo curto?)",
                 got, sizeof(magic));
        return -3;
    }
    if (magic != 0xFEEDFACFu) {
        snprintf(errbuf, errlen, "magic não é Mach-O 64LE: 0x%08x", magic);
        return -4;
    }
    if (access(path, R_OK) != 0) {
        snprintf(errbuf, errlen, "access R_OK negou: %s", strerror(errno));
        return -5;
    }
    return 0;
}

@interface OllViewController : UIViewController
@property (nonatomic, strong) UISwitch *swAimbot, *swEspBox, *swEspLine, *swEspHealth, *swEspName;
@property (nonatomic, strong) UISlider *slFov, *slSmooth;
@property (nonatomic, strong) UILabel *lbFovVal, *lbSmoothVal, *lbStatus;
@property (nonatomic, strong) UIButton *btnInject;
@end

@implementation OllViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    tapLog("--- app abriu, viewDidLoad rodou ---");

    self.view.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    self.title = @"FFExternal";

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-40],
    ]];

    self.swAimbot    = [self makeSwitchRow:@"Aimbot"        inStack:stack];
    self.slFov       = [self makeSliderRow:@"Aimbot FOV"    inStack:stack min:10 max:360 value:150];
    self.lbFovVal    = [self lastValueLabelForSlider:self.slFov];
    self.slSmooth    = [self makeSliderRow:@"Aimbot Smooth" inStack:stack min:1  max:20  value:2];
    self.lbSmoothVal = [self lastValueLabelForSlider:self.slSmooth];
    self.swEspBox    = [self makeSwitchRow:@"ESP Box"       inStack:stack];
    self.swEspLine   = [self makeSwitchRow:@"ESP Line"      inStack:stack];
    self.swEspHealth = [self makeSwitchRow:@"ESP Health"    inStack:stack];
    self.swEspName   = [self makeSwitchRow:@"ESP Name"      inStack:stack];

    // botão com altura explícita — sem depender de contentEdgeInsets
    self.btnInject = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.btnInject setTitle:@"INJETAR" forState:UIControlStateNormal];
    [self.btnInject setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.btnInject.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    self.btnInject.backgroundColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.35 alpha:1.0];
    self.btnInject.layer.cornerRadius = 10;
    self.btnInject.translatesAutoresizingMaskIntoConstraints = NO;
    [self.btnInject.heightAnchor constraintEqualToConstant:56].active = YES;
    self.btnInject.userInteractionEnabled = YES;
    self.btnInject.enabled = YES;
    [self.btnInject addTarget:self action:@selector(onInject) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.btnInject];

    self.lbStatus = [[UILabel alloc] init];
    self.lbStatus.numberOfLines = 0;
    self.lbStatus.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.lbStatus.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.lbStatus.text = @"status: aguardando";
    self.lbStatus.userInteractionEnabled = NO;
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
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:S(kConfigPath)];
    if (!d) return;
    self.swAimbot.on    = [d[@"aimbot"]     boolValue];
    self.swEspBox.on    = [d[@"esp_box"]    boolValue];
    self.swEspLine.on   = [d[@"esp_line"]   boolValue];
    self.swEspHealth.on = [d[@"esp_health"] boolValue];
    self.swEspName.on   = [d[@"esp_name"]   boolValue];
    if (d[@"aimbot_fov"])    self.slFov.value    = [d[@"aimbot_fov"]    floatValue];
    if (d[@"aimbot_smooth"]) self.slSmooth.value = [d[@"aimbot_smooth"] floatValue];
    self.lbFovVal.text    = [NSString stringWithFormat:@"%.0f", self.slFov.value];
    self.lbSmoothVal.text = [NSString stringWithFormat:@"%.0f", self.slSmooth.value];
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
    BOOL ok = [d writeToFile:S(kConfigPath) atomically:YES];
    if (!ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lbStatus.text = [NSString stringWithFormat:
                @"falha ao salvar %@ (permissão? space? plist inválido?)",
                S(kConfigPath)];
        });
    }
    return ok;
}

- (NSString *)describeCode:(int)code {
    switch (code) {
        case 0:   return @"0 ok — dylib carregada";
        case -1:  return @"-1 parâmetro inválido ou processo não achado";
        case -2:  return @"-2 task_for_pid negou (entitlement ou hardened)";
        case -3:  return @"-3 dlopen addr zero";
        case -4:  return @"-4 alloc path falhou";
        case -5:  return @"-5 write path falhou";
        case -6:  return @"-6 alloc slot falhou";
        case -7:  return @"-7 write slot falhou";
        case -8:  return @"-8 alloc shellcode falhou";
        case -9:  return @"-9 write shellcode falhou";
        case -10: return @"-10 protect RX shellcode falhou";
        case -11: return @"-11 alloc stack falhou";
        case -12: return @"-12 protect RW stack falhou";
        case -13: return @"-13 thread_create_running falhou";
        case -14: return @"-14 slot não mudou em 10s (thread não escreveu)";
        case -15: return @"-15 dlopen executou e retornou NULL (path/codesig/arch)";
        case -16: return @"-16 dylib carregou, mas thread não morreu confirmada";
        default:  return [NSString stringWithFormat:@"código desconhecido: %d", code];
    }
}

- (BOOL)copyDylibToDest:(NSError **)err {
    NSString *src = [[NSBundle mainBundle] pathForResource:@"FFOverlay" ofType:@"dylib"];
    if (!src) {
        if (err) *err = [NSError errorWithDomain:@"FF" code:100
                                        userInfo:@{NSLocalizedDescriptionKey: @"FFOverlay.dylib ausente do bundle"}];
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = S(kDylibDest);
    [fm removeItemAtPath:dst error:nil];
    NSError *e = nil;
    if (![fm copyItemAtPath:src toPath:dst error:&e]) {
        if (err) *err = e;
        return NO;
    }
    if (chmod(kDylibDest, 0644) != 0) {
        if (err) *err = [NSError errorWithDomain:@"FF" code:101
                                        userInfo:@{NSLocalizedDescriptionKey:
                                            [NSString stringWithFormat:@"chmod falhou: %s", strerror(errno)]}];
        return NO;
    }
    char eb[256] = {0};
    int rc = localDylibPreflightCheck(kDylibDest, eb, sizeof(eb));
    if (rc != 0) {
        if (err) *err = [NSError errorWithDomain:@"FF" code:102
                                        userInfo:@{NSLocalizedDescriptionKey: S(eb)}];
        return NO;
    }
    return YES;
}

- (void)onInject {
    tapLog("onInject: handler disparou");
    self.btnInject.enabled = NO;
    self.lbStatus.text = @"copiando dylib...";
    tapLog("onInject: label atualizado pra 'copiando dylib...'");

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        tapLog("onInject bg: thread background iniciou");
        NSString *log = @"";
        NSError *cpErr = nil;
        if (![self copyDylibToDest:&cpErr]) {
            NSString *msg = [NSString stringWithFormat:@"falha no pre-flight local: %@",
                             cpErr.localizedDescription ?: @"desconhecido"];
            tapLog([msg UTF8String]);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.lbStatus.text = msg;
                self.btnInject.enabled = YES;
            });
            return;
        }
        tapLog("onInject bg: preflight ok, chamando oll_inject");
        log = [log stringByAppendingString:@"pre-flight local ok (este app lê)\n"];

        int r = oll_inject(kTargetProc, kDylibDest);
        char buf[128];
        snprintf(buf, sizeof(buf), "onInject bg: oll_inject retornou %d", r);
        tapLog(buf);
        log = [log stringByAppendingFormat:@"oll_inject = %d\n%@", r, [self describeCode:r]];

        dispatch_async(dispatch_get_main_queue(), ^{
            self.lbStatus.text = log;
            self.btnInject.enabled = YES;
            tapLog("onInject: label final setado");
        });
    });
}

@end

@interface OllAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation OllAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    tapLog("--- app delegate: didFinishLaunching ---");
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    OllViewController *vc = [[OllViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([OllAppDelegate class]));
    }
}