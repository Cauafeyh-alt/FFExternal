#import <Foundation/Foundation.h>
#include "injector.hpp"
#include <mach/mach.h>
#include <mach/vm_map.h>            // vm_allocate, suportado
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
#include <string.h>
#include <unistd.h>

// --- FURO O BLOQUEIO DO SDK ---
extern "C" {
kern_return_t mach_vm_allocate(vm_map_t target, mach_vm_address_t *address,
                               mach_vm_size_t size, int flags);
kern_return_t mach_vm_deallocate(vm_map_t target, mach_vm_address_t address,
                                 mach_vm_size_t size);
kern_return_t mach_vm_write(vm_map_t target, mach_vm_address_t address,
                            vm_offset_t data, mach_msg_type_number_t dataCnt);
kern_return_t mach_vm_protect(vm_map_t target, mach_vm_address_t address,
                              mach_vm_size_t size, boolean_t set_max,
                              vm_prot_t new_prot);
}

static pid_t oll_find_pid(const char* name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) < 0) return -1;
    struct kinfo_proc* procs = (struct kinfo_proc*)malloc(sz);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &sz, NULL, 0) < 0) { free(procs); return -1; }
    size_t n = sz / sizeof(struct kinfo_proc);
    pid_t pid = -1;
    for (size_t i = 0; i < n; i++) {
        const char* nm = procs[i].kp_proc.p_comm;
        if (strstr(nm, "FreeFire") || strstr(nm, "Garena") || strstr(nm, "freefire")) {
            pid = procs[i].kp_proc.p_pid;
            break;
        }
    }
    free(procs);
    return pid;
}

int oll_inject(const char* process_name, const char* dylib_path) {
    pid_t pid = oll_find_pid(process_name);
    if (pid < 0) return -1;

    task_t target = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &target);
    if (kr != KERN_SUCCESS || target == MACH_PORT_NULL) return -2;

    void* our_dlopen = dlsym(RTLD_DEFAULT, "dlopen");
    if (!our_dlopen) { mach_port_deallocate(mach_task_self(), target); return -3; }
    uintptr_t dlopen_addr = (uintptr_t)our_dlopen;

    size_t path_len = strlen(dylib_path) + 1;
    mach_vm_address_t path_remote = 0;
    kr = mach_vm_allocate(target, &path_remote, path_len, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) { mach_port_deallocate(mach_task_self(), target); return -4; }
    kr = mach_vm_write(target, path_remote, (vm_offset_t)dylib_path,
                       (mach_msg_type_number_t)path_len);
    if (kr != KERN_SUCCESS) {
        mach_vm_deallocate(target, path_remote, path_len);
        mach_port_deallocate(mach_task_self(), target);
        return -5;
    }

    mach_vm_address_t sc_remote = 0;
    kr = mach_vm_allocate(target, &sc_remote, 0x4000, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) { mach_port_deallocate(mach_task_self(), target); return -6; }

    int64_t bl_offset = (int64_t)dlopen_addr - (int64_t)sc_remote;
    if (bl_offset > 0x07FFFFFCLL || bl_offset < -0x08000000LL) {
        mach_vm_deallocate(target, sc_remote, 0x4000);
        mach_port_deallocate(mach_task_self(), target);
        return -7;
    }
    int32_t imm26 = (int32_t)(bl_offset >> 2) & 0x03FFFFFF;
    uint32_t sc[2];
    sc[0] = 0x94000000u | (uint32_t)imm26;
    sc[1] = 0x14000000u;

    kr = mach_vm_write(target, sc_remote, (vm_offset_t)sc, sizeof(sc));
    if (kr != KERN_SUCCESS) {
        mach_vm_deallocate(target, sc_remote, 0x4000);
        mach_port_deallocate(mach_task_self(), target);
        return -8;
    }
    kr = mach_vm_protect(target, sc_remote, 0x4000, FALSE,
                         VM_PROT_READ | VM_PROT_EXECUTE);
    if (kr != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), target);
        return -9;
    }

    arm_thread_state64_t state;
    memset(&state, 0, sizeof(state));
    state.__pc = (uint64_t)sc_remote;
    state.__x[0] = (uint64_t)path_remote;
    state.__x[1] = 2;
    state.__sp = ((uint64_t)sc_remote + 0x3FF0) & ~0xFULL;
    state.__lr = 0;

    thread_act_t thread = MACH_PORT_NULL;
    kr = thread_create_running(target, ARM_THREAD_STATE64,
                               (thread_state_t)&state,
                               ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), target);
        return -10;
    }
    sleep(2);
    thread_terminate(thread);
    mach_port_deallocate(mach_task_self(), thread);
    mach_port_deallocate(mach_task_self(), target);
    return 0;
}