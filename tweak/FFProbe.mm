// tweak/FFProbe.mm — probe com syslog para diagnóstico remoto.
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

__attribute__((constructor))
static void ffprobe_ctor(void) {
    NSLog(@"[FFProbe] ctor entered pid=%d HOME=%s",
          (int)getpid(), getenv("HOME") ?: "(null)");

    // Branch 1: Preferences (funciona em FFExternal, falha em FF sandbox)
    FILE *f = fopen("/var/mobile/Library/Preferences/FFProbe_ok.txt", "w");
    if (f) {
        fprintf(f, "FFProbe constructor rodou (Preferences)\n");
        fprintf(f, "pid alvo: %d\n", (int)getpid());
        fclose(f);
        chmod("/var/mobile/Library/Preferences/FFProbe_ok.txt", 0644);
        NSLog(@"[FFProbe] branch1=OK prefs");
    } else {
        NSLog(@"[FFProbe] branch1=FAIL prefs errno=%d (%s)",
              errno, strerror(errno));
    }

    // Branch 2: Documents do app alvo (funciona em FF)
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
            NSLog(@"[FFProbe] branch2=OK container %s", path);
        } else {
            NSLog(@"[FFProbe] branch2=FAIL container errno=%d (%s)",
                  errno, strerror(errno));
        }
    } else {
        NSLog(@"[FFProbe] HOME=NULL — branch2 pulado");
    }

    NSLog(@"[FFProbe] ctor finished pid=%d", (int)getpid());
}

extern "C" __attribute__((visibility("default")))
int ffprobe_ping(void) {
    return 0x011E;
}