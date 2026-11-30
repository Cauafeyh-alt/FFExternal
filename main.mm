#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include "injector.hpp"

static NSString* const kSharedCfg = @"/var/mobile/FFExternal.plist";

@interface OLLVC : UIViewController
@property (nonatomic, strong) UILabel* statusLabel;
@property (nonatomic, strong) NSMutableDictionary* cfg;
@end

@implementation OLLVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"FFExternal";
    self.cfg = [[NSDictionary dictionaryWithContentsOfFile:kSharedCfg] mutableCopy]
             ?: [NSMutableDictionary dictionary];
    [self buildUI];
}

- (void)toggleChanged:(UISwitch*)s {
    NSString* key = objc_getAssociatedObject(s, "key");
    self.cfg[key] = @(s.on);
    [self.cfg writeToFile:kSharedCfg atomically:YES];
}

- (UILabel*)header:(NSString*)t {
    UILabel* l = [UILabel new];
    l.text = t;
    l.font = [UIFont boldSystemFontOfSize:16];
    return l;
}

- (UISwitch*)addSwitch:(NSString*)title key:(NSString*)key to:(UIStackView*)stack {
    UILabel* l = [UILabel new];
    l.text = title;
    l.font = [UIFont systemFontOfSize:14];
    UISwitch* s = [UISwitch new];
    s.on = [self.cfg[key] boolValue];
    s.tag = [key hash];
    objc_setAssociatedObject(s, "key", key, OBJC_ASSOCIATION_RETAIN);
    [s addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:@[l, s]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionEqualSpacing;
    [stack addArrangedSubview:row];
    return s;
}

- (void)buildUI {
    UIStackView* stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
    ]];

    [stack addArrangedSubview:[self header:@"ESP"]];
    [self addSwitch:@"Box"        key:@"esp_box"    to:stack];
    [self addSwitch:@"Line"       key:@"esp_line"   to:stack];
    [self addSwitch:@"Health bar" key:@"esp_health" to:stack];
    [self addSwitch:@"Name"       key:@"esp_name"   to:stack];

    [stack addArrangedSubview:[self header:@"Aimbot"]];
    [self addSwitch:@"Enable" key:@"aimbot" to:stack];

    UIButton* inject = [UIButton buttonWithType:UIButtonTypeSystem];
    [inject setTitle:@"Inject into Free Fire" forState:UIControlStateNormal];
    inject.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    inject.backgroundColor = [UIColor systemGreenColor];
    [inject setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    inject.layer.cornerRadius = 10;
    inject.translatesAutoresizingMaskIntoConstraints = NO;
    [inject.heightAnchor constraintEqualToConstant:52].active = YES;
    [inject addTarget:self action:@selector(inject) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:inject];

    self.statusLabel = [UILabel new];
    self.statusLabel.text = @"idle — abra o Free Fire primeiro";
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.font = [UIFont systemFontOfSize:12];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    [stack addArrangedSubview:self.statusLabel];
}

- (void)inject {
    self.statusLabel.text = @"injecting...";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString* src = [[NSBundle mainBundle] pathForResource:@"FFOverlay" ofType:@"dylib"];
        NSString* dst = @"/var/mobile/FFExternal_FFOverlay.dylib";
        if (!src) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = @"FFOverlay.dylib não encontrado no bundle";
            });
            return;
        }
        NSFileManager* fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dst error:nil];
        NSError* err = nil;
        if (![fm copyItemAtPath:src toPath:dst error:&err]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = [NSString stringWithFormat:@"copy falhou: %@", err.localizedDescription];
            });
            return;
        }
        int r = oll_inject("FreeFire", dst.UTF8String);
        NSString* msg;
        switch (r) {
            case 0:   msg = @"injetado. troque pro Free Fire."; break;
            case -1:  msg = @"Free Fire não está rodando"; break;
            case -2:  msg = @"task_for_pid falhou (sem entitlement?)"; break;
            case -3:  msg = @"dlopen não resolvido"; break;
            case -4:  msg = @"vm_allocate path falhou"; break;
            case -5:  msg = @"vm_write path falhou"; break;
            case -6:  msg = @"vm_allocate shellcode falhou"; break;
            case -7:  msg = @"dlopen fora do range do bl"; break;
            case -8:  msg = @"vm_write shellcode falhou"; break;
            case -9:  msg = @"vm_protect falhou"; break;
            case -10: msg = @"thread_create_running falhou"; break;
            default:  msg = [NSString stringWithFormat:@"erro %d", r];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.text = msg;
        });
    });
}

@end

@interface OLLAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow* window;
@end
@implementation OLLAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UINavigationController* nav = [[UINavigationController alloc]
        initWithRootViewController:[[OLLVC alloc] init]];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char* argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil,
            NSStringFromClass([OLLAppDelegate class]));
    }
}