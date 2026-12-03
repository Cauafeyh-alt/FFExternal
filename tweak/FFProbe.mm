// tweak/FFProbe.mm — probe com syslog para diagnóstico remoto.
// Marker REAL: FFProbe_ok.txt só é escrito quando o constructor rodou
// dentro do processo alvo E conseguiu ao menos abrir um path de escrita.
// Não é escrita cega do app — é prova de injeção + constructor.

#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>

static void ProbeWriteOK(const char *path, const char *branch) {
    FILE *f = fopen(path, "w");
    if (!f) {
        NSLog(@"[FFProbe] marker FALHOU em %s errno=%d (%s)",
              path, errno, strerror(errno));
        return;
    }
    fprintf(f, "FFProbe constructor rodou (%s)\n", branch);
    fprintf(f, "pid alvo: %d\n", (int)getpid());
    fprintf(f, "uid: %d\n", (int)getuid());
    fclose(f);
    chmod(path, 0644);
    NSLog(@"[FFProbe] marker OK em %s branch=%s pid=%d", path, branch, (int)getpid());
}

__attribute__((constructor))
static void ffprobe_ctor(void) {
    NSLog(@"[FFProbe] ctor entered pid=%d HOME=%s uid=%d",
          (int)getpid(), getenv("HOME") ?: "(null)", (int)getuid());

    // Branch 1: /var/mobile (o caminho que o FFExternal.app escaneia)
    ProbeWriteOK("/var/mobile/FFProbe_ok.txt", "var-mobile");

    // Branch 2: Preferences (funciona se FF tiver acesso)
    ProbeWriteOK("/var/mobile/Library/Preferences/FFProbe_ok.txt", "prefs");

    // Branch 3: Documents do próprio alvo (se HOME existir)
    const char *home = getenv("HOME");
    if (home) {
        char path[512];
        snprintf(path, sizeof(path), "%s/Documents/FFProbe_ok.txt", home);
        ProbeWriteOK(path, "container");
    } else {
        NSLog(@"[FFProbe] HOME=NULL — branch container pulado");
    }

    NSLog(@"[FFProbe] ctor finished pid=%d", (int)getpid());
}

extern "C" __attribute__((visibility("default")))
int ffprobe_ping(void) {
    return 0x011E;
}