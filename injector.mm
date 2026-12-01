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
}

static const char* kCanonicalDylibPath = "/var/mobile/FFOverlay.dylib";

static void injectLog(const char *msg) {
    FILE *f = fopen("/var/mobile/onInject.log", "a");
    if (f) { fprintf(f, "%s\n", msg); fclose(f); }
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

// Retornos:
//    0   thread criada, dlopen executou (arquivo do probe é a confirmação real)
//   -1   parâmetro / pid / path
//   -2   task_for_pid
//   -3   dlsym(dlopen) ou dlsym(pthread_exit) falhou
//   -4   alloc path
//   -5   write path
//   -6   alloc stack
//   -7   thread_create_running
int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;
    mach_vm_address_t dlopen_addr = 0;
    mach_vm_address_t pthread_exit_addr = 0;
    mach_vm_address_t path_addr = 0;
    mach_vm_address_t stack_addr = 0;
    size_t path_len = 0;
    size_t stack_size = 0x100000;
    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = KERN_SUCCESS;
    int ret = 0;
    char buf[256];

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (strcmp(dylib_path, kCanonicalDylibPath) != 0) { ret = -1; goto out; }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    // dlsym resolve o endereço REAL na shared cache. &dlopen daria o slot GOT do app.
    dlopen_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen");
    pthread_exit_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "pthread_exit");
    snprintf(buf, sizeof(buf), "injector: dlopen=0x%llx pthread_exit=0x%llx",
             (unsigned long long)dlopen_addr, (unsigned long long)pthread_exit_addr);
    injectLog(buf);

    if (!dlopen_addr || !pthread_exit_addr) { ret = -3; goto out; }

    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    if (mach_vm_protect(task, stack_addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -6; goto out; }

    // Setup: PC = dlopen, x0 = path, x1 = RTLD_NOW, LR = pthread_exit.
    // Sem shellcode próprio. Sem mach_vm_protect(RX) em região nova.
    // Tudo que executa está em libdyld/libsystem (signed, shared cache).
    // Sem crash do alvo por CODESIGNING.
    arm_thread_state64_t state = {0};
    state.__pc = dlopen_addr;
    state.__x[0] = path_addr;
    state.__x[1] = 2; // RTLD_NOW
    state.__lr = pthread_exit_addr;
    state.__sp = stack_addr + stack_size - 64;

    kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) { thread = MACH_PORT_NULL; ret = -7; goto out; }

    injectLog("injector: thread criada com pc=dlopen, lr=pthread_exit");

out:
    if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);

    // stack e path ficam alocados no alvo de propósito: dlopen usa o path enquanto carrega,
    // e libera depois é seguro só se dylib já está mapeada — vaza um pouco por execução.
    if (task != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), task);

    snprintf(buf, sizeof(buf), "injector: retornando %d", ret);
    injectLog(buf);
    return ret;
}