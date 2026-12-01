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

int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;
    mach_vm_address_t dlopen_addr = 0;
    mach_vm_address_t pthread_create_addr = 0;
    mach_vm_address_t pause_addr = 0;
    mach_vm_address_t path_addr = 0;
    mach_vm_address_t stack_addr = 0;
    mach_vm_address_t pthread_out_addr = 0;
    size_t path_len = 0;
    size_t stack_size = 0x100000;
    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = KERN_SUCCESS;
    int ret = 0;
    char buf[256];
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
    pthread_create_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "pthread_create");
    pause_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "pause");
    
    snprintf(buf, sizeof(buf), "injector: dlopen=0x%llx pthread_create=0x%llx pause=0x%llx",
             (unsigned long long)dlopen_addr, (unsigned long long)pthread_create_addr, (unsigned long long)pause_addr);
    injectLog(buf);

    if (!dlopen_addr || !pthread_create_addr || !pause_addr) { ret = -3; goto out; }

    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    if (mach_vm_allocate(task, &pthread_out_addr, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -7; goto out; }
    if (mach_vm_protect(task, stack_addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -8; goto out; }

    // Cria uma thread limpa com TLS pro dlopen. Sem crash de mutex.
    state.__pc = pthread_create_addr;
    state.__x[0] = pthread_out_addr;  // &pthread_t
    state.__x[1] = 0;                 // NULL (default attrs)
    state.__x[2] = dlopen_addr;       // start_routine
    state.__x[3] = path_addr;         // arg
    state.__lr = pause_addr;          // park a thread bootstrap
    state.__sp = stack_addr + stack_size - 64;

    kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) { thread = MACH_PORT_NULL; ret = -9; goto out; }

    injectLog("injector: thread criada chamando pthread_create");

out:
    if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);
    if (task != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), task);

    snprintf(buf, sizeof(buf), "injector: retornando %d", ret);
    injectLog(buf);
    return ret;
}