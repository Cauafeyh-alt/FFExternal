#include "injector.hpp"
#include "mach_vm_shim.h"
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

extern "C" void oll_pthread_bootstrap(void*, void*, void*, void*, void*);
extern "C" uint64_t oll_pthread_bootstrap_size;

static const char* kCanonicalDylibPath = "/var/mobile/FFOverlay.dylib";
static const char* kCanonicalProbePath = "/var/mobile/FFOverlay_probe.dylib";

static bool IsAllowedPath(const char* p) {
    if (!p) return false;
    return strcmp(p, kCanonicalDylibPath) == 0
        || strcmp(p, kCanonicalProbePath) == 0;
}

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
    mach_vm_address_t stub_remote = 0;
    
    size_t path_len = 0;
    mach_vm_size_t stack_size = 0x100000;
    
    // Variavel do stub_size movida pro topo para o C++ nao chiar do goto
    mach_vm_size_t stub_size = (mach_vm_size_t)oll_pthread_bootstrap_size; 
    
    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = KERN_SUCCESS;
    int ret = 0;
    char buf[512];
    arm_thread_state64_t state = {0};

    void* set_self = NULL;
    uint64_t v = 0;
    mach_vm_size_t got = 0;

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (!IsAllowedPath(dylib_path)) {
        injectLog("injector: path rejeitado");
        ret = -1; goto out;
    }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    dlopen_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen");
    pause_addr  = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "pause");
    set_self    = resolve_pthread_set_self();

    if (!dlopen_addr || !pause_addr || !set_self) { ret = -3; goto out; }

    // 1. path da dylib no target
    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, (mach_vm_size_t)path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    // 2. _pthread struct zeroed
    if (mach_vm_allocate(task, &pthread_struct_addr, 0x800, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }

    // 3. slot para o pthread_t
    if (mach_vm_allocate(task, &pthread_t_slot, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -7; goto out; }

    // 4. stack
    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -8; goto out; }
    if (mach_vm_protect(task, stack_addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -9; goto out; }

    // 5. copia do shellcode para o target
    if (mach_vm_allocate(task, &stub_remote, stub_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -11; goto out; }
    if (mach_vm_write(task, stub_remote, (vm_offset_t)(uintptr_t)&oll_pthread_bootstrap, (mach_msg_type_number_t)stub_size) != KERN_SUCCESS) { ret = -12; goto out; }
    if (mach_vm_protect(task, stub_remote, stub_size, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) { ret = -13; goto out; }

    snprintf(buf, sizeof(buf), "injector: stub copiado no target=0x%llx size=%llu", (unsigned long long)stub_remote, (unsigned long long)stub_size);
    injectLog(buf);

    // 6. cria thread apontando pra COPIA no target
    state.__pc = (uint64_t)stub_remote;
    state.__x[0] = (uint64_t)path_addr;
    state.__x[1] = (uint64_t)pthread_t_slot;
    state.__x[2] = (uint64_t)(uintptr_t)set_self;
    state.__x[3] = (uint64_t)dlopen_addr;
    state.__x[4] = (uint64_t)pause_addr;
    state.__sp = (uint64_t)(stack_addr + stack_size - 64);
    state.__lr = (uint64_t)pause_addr;

    kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) { thread = MACH_PORT_NULL; ret = -10; goto out; }

    injectLog("injector: thread criada — stub copiado chamando _pthread_set_self + dlopen");

    // 7. polling do pthread_t
    for (int i = 0; i < 100; ++i) {
        usleep(100000);
        got = 0;
        if (mach_vm_read_overwrite(task, pthread_t_slot, 8, (mach_vm_address_t)&v, &got) == KERN_SUCCESS && got == 8 && v != 0) {
            snprintf(buf, sizeof(buf), "injector: pthread_t setado (0x%llx)", (unsigned long long)v);
            injectLog(buf);
            break;
        }
    }
    if (v == 0) {
        injectLog("injector: AVISO — pthread_t nao setado em 10s");
        ret = -14;
        goto out;
    }

out:
    if (stub_remote) mach_vm_deallocate(task, stub_remote, stub_size);
    if (stack_addr) mach_vm_deallocate(task, stack_addr, stack_size);
    if (pthread_t_slot) mach_vm_deallocate(task, pthread_t_slot, 8);
    if (pthread_struct_addr) mach_vm_deallocate(task, pthread_struct_addr, 0x800);
    if (path_addr) mach_vm_deallocate(task, path_addr, (mach_vm_size_t)path_len);

    if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);
    if (task != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), task);

    snprintf(buf, sizeof(buf), "injector: retornando %d", ret);
    injectLog(buf);
    return ret;
}