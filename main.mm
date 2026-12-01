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

static const char* kConfigPath = "/var/mobile/FFExternal.plist";
static const char* kTargetProc = "FreeFire";
static const char* kTapLog     = "/var/mobile/onInject.log";
static const char* kOverlayOk  = "/var/mobile/Library/Preferences/FFOverlay_ok.txt";
static const char* kFFBundleID = "com.dts.freefireth";

static NSString *S(const char *c) { return c ? [NSString stringWithUTF8String:c] : @""; }

static void tapLog(const char *msg) {
    FILE *f = fopen(kTapLog, "a");
    if (!f) return;
    fprintf(f, "%s\n", msg ? msg : "(null)");
    fflush(f);
    fclose(f);
}

static pid_t find_pid_named(const char* name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc*)malloc(size);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) { free(procs); return -1; }
    size_t n = size / sizeof(struct kinfo_proc);
    pid_t pid = -1;
    for (size_t i = 0; i < n; ++i) {
        if (strstr(procs[i].kp_proc.p_comm, name)) {
            pid = procs[i].kp_proc.p_pid; break;
        }
    }
    free(procs);
    return pid;
}

// Acha a pasta do sandbox do Free Fire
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

static BOOL overlayExists(void) {
    if (access(kOverlayOk, F_OK) == 0) return YES;
    NSString *ffDir = findFFContainer();
    if (ffDir) {
        NSString *probe = [NSString stringWithFormat:@"%@/Documents/FFOverlay_ok.txt", ffDir];
        if (access([probe UTF8String], F_OK) == 0) return YES;
    }
    return NO;
}

static int localDylibPreflightCheck(const char *path, char *errbuf, size_t errlen) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { snprintf(errbuf, errlen, "open falhou: %s", strerror(errno)); return -1; }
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
    if (got < sizeof(magic)) { snprintf(errbuf, errlen, "header incompleto"); return -3; }
    if (magic != 0xFEEDFACFu) { snprintf(errbuf, errlen, "magic inválido"); return -4; }
    if (access(path, R_OK) != 0) { snprintf(errbuf, errlen, "access R_OK negou"); return -5; }
    return 0;
}

@interface OllViewController : UIViewController
@property (nonatomic, strong) UISwitch *swAimbot, *swEspBox, *swEspLine, *swEspHealth, *swEspName;
@property (nonatomic, strong) UISlider *slFov, *slSmooth;
@property (nonatomic, strong) UILabel *lbStatus;
@property (nonatomic, strong) UIButton *btnInject;
@end

@implementation OllViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    tapLog("--- app abriu, viewDidLoad rodou ---");
    self.view.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    self.title = @"FFExternal";

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
    ]];

    self.btnInject = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.btnInject setTitle:@"INJETAR OVERLAY" forState:UIControlStateNormal];
    [self.btnInject setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.btnInject.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    self.btnInject.backgroundColor = [UIColor colorWithRed:0.85 green:0.20 blue:0.35 alpha:1.0];
    self.btnInject.layer.cornerRadius = 10;
    [self.btnInject.heightAnchor constraintEqualToConstant:56].active = YES;
    [self.btnInject addTarget:self action:@selector(onInject) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.btnInject];

    self.lbStatus = [[UILabel alloc] init];
    self.lbStatus.numberOfLines = 0;
    self.lbStatus.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.lbStatus.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.lbStatus.text = @"status: aguardando";
    [stack addArrangedSubview:self.lbStatus];
}

- (void)onInject {
    tapLog("onInject: handler disparou");
    self.btnInject.enabled = NO;
    unlink(kOverlayOk);
    self.lbStatus.text = @"copiando dylib pro container do FF...";

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *ffDir = findFFContainer();
        if (!ffDir) {
            [self updateStatus:@"ERRO: container do Free Fire não achado."];
            return;
        }

        // Cria pasta tmp no FF e copia a dylib pra lá
        NSString *tmpDir = [NSString stringWithFormat:@"%@/tmp", ffDir];
        NSString *destPath = [NSString stringWithFormat:@"%@/FFOverlay.dylib", tmpDir];
        
        [[NSFileManager defaultManager] createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:nil];
        
        NSString *src = [[NSBundle mainBundle] pathForResource:@"FFOverlay" ofType:@"dylib"];
        [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil];
        NSError *cpErr = nil;
        if (![[NSFileManager defaultManager] copyItemAtPath:src toPath:destPath error:&cpErr]) {
            NSString *msg = [NSString stringWithFormat:@"ERRO cópia: %@", cpErr.localizedDescription];
            [self updateStatus:msg];
            return;
        }
        chmod([destPath UTF8String], 0755); // Permissão total
        
        [self updateStatus:@"dylib no container do FF. Injetando..."];
        tapLog([[NSString stringWithFormat:@"main: dylib copiada pra %@", destPath] UTF8String]);

        int r = oll_inject(kTargetProc, [destPath UTF8String]);
        char buf[128];
        snprintf(buf, sizeof(buf), "onInject bg: oll_inject retornou %d", r);
        tapLog(buf);

        BOOL loaded = NO;
        for (int i = 0; i < 50; ++i) {
            if (overlayExists()) { loaded = YES; break; }
            usleep(100000);
        }
        
        NSString *final;
        if (loaded) {
            final = @"OVERLAY CARREGOU!";
        } else if (r == -15) {
            final = @"FALHOU: dlopen recusou (dyld bloqueou a dylib)";
        } else {
            final = [NSString stringWithFormat:@"FALHOU\noll_inject = %d", r];
        }
        
        [self updateStatus:final];
    });
}

- (void)updateStatus:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.lbStatus.text = text;
        self.btnInject.enabled = YES;
    });
}

@end

@interface OllAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation OllAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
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