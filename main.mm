// main.mm — SUBSTITUIR o bloco de kProbeOk/probeExists por isto.
// Mantém o resto do arquivo intacto.

#include <sys/sysctl.h>
#include <sys/stat.h>

static const char* kProbeOk    = "/var/mobile/Library/Preferences/FFProbe_ok.txt";
static const char* kProbeTmp   = "/tmp/FFProbe_ok.txt";
static const char* kFFBundleID = "com.dts.freefireth";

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

// Varre /var/mobile/Containers/Data/Application/<UUID>/ e checa
// o metadata plist para achar o container do FreeFire.
// Requer platform-application (TrollStore) — FFExternal tem.
static BOOL probeExistsInTargetContainer(void) {
    if (find_pid_named("FreeFire") <= 0) return NO;

    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString*> *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
    for (NSString *u in uuids) {
        NSString *dir  = [base strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:u];
        NSString *meta = [dir  strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:
                          @".com.apple.mobile_container_manager.metadata.plist"];
        NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:meta];
        if (!m) continue;
        NSString *ident = m[@"MCMMetadataIdentifier"];
        if (![ident isEqualToString:@(kFFBundleID)]) continue;

        NSString *probe = [dir strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:
                           @"Documents/FFProbe_ok.txt"];
        if (access([probe UTF8String], F_OK) == 0) {
            tapLog("probe: achado no container do FF");
            return YES;
        }
    }
    return NO;
}

static BOOL probeExists(void) {
    if (access(kProbeOk,  F_OK) == 0) {
        tapLog("probe: achado em kProbeOk");
        return YES;
    }
    if (access(kProbeTmp, F_OK) == 0) {
        tapLog("probe: achado em kProbeTmp");
        return YES;
    }
    if (probeExistsInTargetContainer()) return YES;
    tapLog("probe: NÃO achado em nenhum caminho");
    return NO;
}