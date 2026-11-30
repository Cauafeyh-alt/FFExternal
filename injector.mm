#include "injector.hpp"
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <mach-o/dyld_images.h>
#include <sys/sysctl.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>

extern "C" {
    kern_return_t mach_vm_allocate(vm_map_t target, mach_vm_address_t *address, mach_vm_size_t size, int flags);
    kern_return_t mach_vm_write(vm_map_t target_task, mach_vm_address_t address, vm_offset_t data, mach_msg_type_number_t dataCnt);
    kern_return_t mach_vm_protect(vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size, boolean_t set_maximum, vm_prot_t new_protection);
    kern_return_t mach_vm_deallocate(vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size);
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
    pid_t pid = find_pid(target_proc);
    if (pid <= 0) return -1;

    task_t task = MACH_PORT_NULL;
    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        return -2;
    }

    // Pega o endereço do dlopen local. No iOS, a shared cache (libdyld) 
    // tem o mesmo endereço base em todos os processos.
    mach_vm_address_t dlopen_addr = (mach_vm_address_t)(uintptr_t)&dlopen;
    if (!dlopen_addr) return -3;

    mach_vm_address_t path_addr = 0;
    size_t path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -4;
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) return -5;

    uint32_t shellcode[] = {
        // x16 = dlopen_addr (MOVZ/MOVK)
        (uint32_t)(0xD2800000 | ((dlopen_addr & 0xFFFF) << 5) | 16),
        (uint32_t)(0xF2A00000 | (((dlopen_addr >> 16) & 0xFFFF) << 5) | 16),
        (uint32_t)(0xF2C00000 | (((dlopen_addr >> 32) & 0xFFFF) << 5) | 16),
        (uint32_t)(0xF2E00000 | (((dlopen_addr >> 48) & 0xFFFF) << 5) | 16),

        // x0 = path_addr (MOVZ/MOVK)
        (uint32_t)(0xD2800000 | ((path_addr & 0xFFFF) << 5) | 0),
        (uint32_t)(0xF2A00000 | (((path_addr >> 16) & 0xFFFF) << 5) | 0),
        (uint32_t)(0xF2C00000 | (((path_addr >> 32) & 0xFFFF) << 5) | 0),
        (uint32_t)(0xF2E00000 | (((path_addr >> 48) & 0xFFFF) << 5) | 0),

        0xD2800041, // mov x1, #2 (RTLD_NOW)
        0xD63F0200, // blr x16 (chama dlopen)
        0x14000000  // b . (loop infinito, estaciona a thread sem crashar)
    };
    size_t sc_len = sizeof(shellcode);

    mach_vm_address_t sc_addr = 0;
    if (mach_vm_allocate(task, &sc_addr, sc_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -6;
    if (mach_vm_write(task, sc_addr, (vm_offset_t)shellcode, (mach_msg_type_number_t)sc_len) != KERN_SUCCESS) return -8;
    if (mach_vm_protect(task, sc_addr, sc_len, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) return -9;

    mach_vm_address_t stack_addr = 0;
    size_t stack_size = 0x100000;
    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -10;
    
    arm_thread_state64_t state = {0};
    state.__pc = sc_addr;
    state.__sp = stack_addr + stack_size - 16;
    state.__lr = 0;

    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS) return -11;

    return 0;
}