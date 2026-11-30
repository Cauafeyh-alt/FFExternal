// tweak/FFProbe.mm — dylib trivial pra testar só o caminho de injeção.
// Zero hook, zero overlay, zero leitura de memória. Só prova "constructor rodou".
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

static const char *kProbePath = "/var/mobile/Library/Preferences/FFProbe_ok.txt";

__attribute__((constructor))
static void ffprobe_ctor(void) {
    FILE *f = fopen(kProbePath, "w");
    if (f) {
        fprintf(f, "FFProbe constructor rodou\n");
        fprintf(f, "pid alvo: %d\n", (int)getpid());
        fclose(f);
        chmod(kProbePath, 0644);
    } else {
        FILE *g = fopen("/tmp/FFProbe_ok.txt", "w");
        if (g) {
            fprintf(g, "FFProbe fallback /tmp (fopen principal falhou: %s)\n", strerror(errno));
            fprintf(g, "pid alvo: %d\n", (int)getpid());
            fclose(g);
        }
    }
}

extern "C" __attribute__((visibility("default")))
int ffprobe_ping(void) {
    return 0x011E;
}