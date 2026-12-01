// tweak/FFProbe.mm — dylib trivial pra testar injeção.
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

__attribute__((constructor))
static void ffprobe_ctor(void) {
    // 1) Tenta no /var/mobile/Library/Preferences
    FILE *f = fopen("/var/mobile/Library/Preferences/FFProbe_ok.txt", "w");
    if (f) {
        fprintf(f, "FFProbe constructor rodou (Preferences)\n");
        fprintf(f, "pid alvo: %d\n", (int)getpid());
        fclose(f);
        chmod("/var/mobile/Library/Preferences/FFProbe_ok.txt", 0644);
    }
    
    // 2) Tenta no Documents do app alvo usando C puro (evita NSString e erros de digitação)
    const char *home = getenv("HOME");
    if (home) {
        char path[512];
        snprintf(path, sizeof(path), "%s/Documents/FFProbe_ok.txt", home);
        
        FILE *f2 = fopen(path, "w");
        if (f2) {
            fprintf(f2, "FFProbe constructor rodou (Container)\n");
            fprintf(f2, "pid alvo: %d\n", (int)getpid());
            fclose(f2);
            chmod(path, 0644);
        }
    }
}

extern "C" __attribute__((visibility("default")))
int ffprobe_ping(void) {
    return 0x011E;
}