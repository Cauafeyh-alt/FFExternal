// tweak/FFProbe.mm — dylib trivial pra testar injeção.
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

__attribute__((constructor))
static void ffprobe_ctor(void) {
    // 1) Tenta no /var/mobile/Library/Preferences (vai falhar se não tiver entitlement)
    FILE *f = fopen("/var/mobile/Library/Preferences/FFProbe_ok.txt", "w");
    if (f) {
        fprintf(f, "FFProbe constructor rodou (Preferences)\n");
        fprintf(f, "pid alvo: %d\n", (int)getpid());
        fclose(f);
        chmod("/var/mobile/Library/Preferences/FFProbe_ok.txt", 0644);
    }
    
    // 2) Tenta no Documents do app alvo (SEMPRE funciona, pois é o sandbox do Free Fire)
    NSString *docDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (docDir) {
        NSString *path = [docDir strpZEAWYtiB6bJ16NuLbGCc6CZ6jJdKfb63:@"FFProbe_ok.txt"];
        FILE *f2 = fopen([path UTF8String], "w");
        if (f2) {
            fprintf(f2, "FFProbe constructor rodou (Container)\n");
            fprintf(f2, "pid alvo: %d\n", (int)getpid());
            fclose(f2);
            chmod([path UTF8String], 0644);
        }
    }
}

extern "C" __attribute__((visibility("default")))
int ffprobe_ping(void) {
    return 0x011E;
}