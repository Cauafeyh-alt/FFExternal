// injector.mm — Mach thread + dlopen remoto com TSD inicializado.
// Correção 1: thread crua passa por _pthread_set_self antes de dlopen.
// Correção 3: registra dylib carregada para polling pós-injeção.

#include "injector.hpp"
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <sys/sysctl.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>

extern "C" {
    kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t*, mach_vm_size_t, int);
    kern_return_t mach_vm_write(vm_map_t, mach_vm_address_t, vm_offset_t, mach_msg_type_number_t);
    kern_return_t mach_vm_protect(vm_map_t, mach_vm_address_t, mach_vm_size_t, boolean_t, vm_prot_t);
    kern_return_t mach_vm_deallocate(vm_map_t, mach_vm_address_t, mach_vm_size_t);
    void oll_pthread_bootstrap(void*, void*, void*, void*, void*);
}

// Endereço do stub, resolvido em runtime pelo dlsym do próprio injetor.
static void* stub_addr(void) {
    return (void*)&oll_pthread_bootstrap;
}

static const char* kCanonicalDylibPath = "/var/mobile/FFOverlay.dylib";

static void injectLog(const char *msg) {
    FILE *f = fopen("/var/mobile/onInject.log", "a");
    if (f) { fprintf(f, "%s\n", msg); fflush(f); fclose(f); }
}

static pid_t find_pid(const char* name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc*)malloc(size);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) { free(procs); return -1; }
    size_t n = size / sizeof(struct kinfo_proc);
    pid_t pid = -1;
    for (size_t i = 0; i < n; ++i) {
        const char* nm = procs[i].kp_proc.p_comm;
        if (strstr(nm, name)) { pid = procs[i].kp_proc.p_pid; break; }
    }
    free(procs);
    return pid;
}

// _pthread_set_self é privado; resolver via dlopen no libsystem_pthread.
static void* resolve_pthread_set_self(void) {
    void *h = dlopen("/usr/lib/system/libsystem_pthread.dylib", RTLD_NOW);
    if (!h) return NULL;
    void *sym = dlsym(h, "_pthread_set_self");
    if (!sym) sym = dlsym(h, "pthread_set_self");
    return sym;
}

int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;
    mach_vm_address_t dlopen_addr = 0;
    mach_vm_address_t pause_addr = 0;
    mach_vm_address_t path_addr = 0;
    mach_vm_address_t pthread_struct_addr = 0;
    mach_vm_address_t stack_addr = 0;
    mach_vm_address_t pthread_t_slot = 0;
    size_t path_len = 0;
    size_t stack_size = 0x100000;
    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = KERN_SUCCESS;
    int ret = 0;
    char buf[512];
    arm_thread_state64_t state = {0};

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (strcmp(dylib_path, kCanonicalDylibPath) != 0) { ret = -1; goto out; }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    dlopen_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen");
    pause_addr  = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "pause");
    void* set_self = resolve_pthread_set_self();

    snprintf(buf, sizeof(buf),
             "injector: dlopen=0x%llx pause=0x%llx set_self=0x%llx stub=0x%llx",
             (unsigned long long)dlopen_addr,
             (unsigned long long)pause_addr,
             (unsigned long long)(uintptr_t)set_self,
             (unsigned long long)(uintptr_t)stub_addr());
    injectLog(buf);

    if (!dlopen_addr || !pause_addr || !set_self) { ret = -3; goto out; }

    // ---- 1. path da dylib no target ----
    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        ret = -4; goto out;
    }
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path,
                      (mach_msg_type_number_t)path_len) != KERN_SUCCESS) {
        ret = -5; goto out;
    }

    // ---- 2. _pthread struct zeroed no target ----
    // iOS 15 _pthread é ~0x700 bytes; 0x800 cobre com folga.
    // VM_ALLOCATE entrega página zeroed — memset implícito.
    if (mach_vm_allocate(task, &pthread_struct_addr, 0x800, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        ret = -6; goto out;
    }

    // ---- 3. slot para o pthread_t devolvido ----
    if (mach_vm_allocate(task, &pthread_t_slot, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        ret = -7; goto out;
    }

    // ---- 4. stack da thread ----
    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        ret = -8; goto out;
    }
    if (mach_vm_protect(task, stack_addr, stack_size, false,
                        VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        ret = -9; goto out;
    }

    // ---- 5. cria thread crua em cima do stub ----
    // x0 = path          (arg 1: path da dylib)
    // x1 = pthread_t_slot(arg 2: &pthread_t)
    // x2 = set_self      (arg 3: _pthread_set_self)
    // x3 = dlopen_addr   (arg 4: dlopen)
    // x4 = pause_addr    (arg 5: pause)
    // sp = topo do stack
    // lr = pause_addr    (fallback caso o stub retorne — não deve)
    state.__pc = (uint64_t)(uintptr_t)stub_addr();
    state.__x[0] = (uint64_t)path_addr;
    state.__x[1] = (uint64_t)pthread_t_slot;
    state.__x[2] = (uint64_t)(uintptr_t)set_self;
    state.__x[3] = (uint64_t)dlopen_addr;
    state.__x[4] = (uint64_t)pause_addr;
    state.__sp = (uint64_t)(stack_addr + stack_size - 64);
    state.__lr = (uint64_t)pause_addr;

    kr = thread_create_running(task, ARM_THREAD_STATE64,
                               (thread_state_t)&state,
                               ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) {
        thread = MACH_PORT_NULL; ret = -10; goto out;
    }

    injectLog("injector: thread criada — stub chamando _pthread_set_self + dlopen");

    // ---- 6. espera o slot do pthread_t mudar (max 10s) ----
    // Se _pthread_set_self rodou, o slot vira != 0.
    // Se o ctor da dylib rodou, FFProbe_ok aparece — polling extra no chamador.
    {
        uint64_t v = 0;
        for (int i = 0; i < 100; ++i) {
            usleep(100000);
            vm_size_t got = 0;
            if (mach_vm_read_overwrite(task, pthread_t_slot, 8,
                                       (mach_vm_address_t)&v, &got) == KERN_SUCCESS
                && got == 8 && v != 0) {
                snprintf(buf, sizeof(buf),
                         "injector: pthread_t setado (0x%llx) — bootstrap OK",
                         (unsigned long long)v);
                injectLog(buf);
                break;
            }
        }
        if (v == 0) {
            injectLog("injector: AVISO — pthread_t não setado em 10s (probe pode não ter carregado)");
        }
    }

out:
    if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);
    if (task != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), task);

    snprintf(buf, sizeof(buf), "injector: retornando %d", ret);
    injectLog(buf);
    return ret;
}