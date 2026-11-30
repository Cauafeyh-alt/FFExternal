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
    kern_return_t mach_vm_read_overwrite(vm_map_read_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t*);
}

static const char* kCanonicalDylibPath = "/var/mobile/FFOverlay.dylib";
static const uint64_t kSlotSentinel = 0xDEADBEEFDEADBEEFULL;

struct Region { mach_vm_address_t addr; mach_vm_size_t size; bool live; };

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

static void emit_mov_imm64(uint32_t* out, int rd, uint64_t imm) {
    out[0] = 0xD2800000u | ((uint32_t)((imm      ) & 0xFFFFu) << 5) | (uint32_t)(rd & 31);
    out[1] = 0xF2A00000u | ((uint32_t)((imm >> 16) & 0xFFFFu) << 5) | (uint32_t)(rd & 31);
    out[2] = 0xF2C00000u | ((uint32_t)((imm >> 32) & 0xFFFFu) << 5) | (uint32_t)(rd & 31);
    out[3] = 0xF2E00000u | ((uint32_t)((imm >> 48) & 0xFFFFu) << 5) | (uint32_t)(rd & 31);
}

static void free_region(task_t t, Region& r) {
    if (r.live && r.addr) mach_vm_deallocate(t, r.addr, r.size);
    r.addr = 0; r.size = 0; r.live = false;
}

int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;
    mach_vm_address_t dlopen_addr = 0;
    Region rPath = {0,0,false}, rSlot = {0,0,false}, rSc = {0,0,false}, rStack = {0,0,false};
    thread_act_t thread = MACH_PORT_NULL;
    int ret = 0;
    int thread_confirmed_dead = 0;
    int dlopen_ran = 0;
    int parked = 0;
    uint64_t dlopen_result = kSlotSentinel;
    size_t path_len = 0;
    size_t sc_len = 0;
    size_t stack_size = 0x100000;
    uint64_t park_pc_offset = 0;
    uint32_t shellcode[16];
    int w = 0;
    uint64_t sentinel = kSlotSentinel;
    arm_thread_state64_t state = {0};
    arm_thread_state64_t ts = {0};
    mach_msg_type_number_t tc = 0;
    kern_return_t kr = KERN_SUCCESS;
    kern_return_t tkr = KERN_FAILURE;

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (strcmp(dylib_path, kCanonicalDylibPath) != 0) { ret = -1; goto out; }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    dlopen_addr = (mach_vm_address_t)(uintptr_t)&dlopen;
    if (!dlopen_addr) { ret = -3; goto out; }

    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &rPath.addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    rPath.size = path_len; rPath.live = true;
    if (mach_vm_write(task, rPath.addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    if (mach_vm_allocate(task, &rSlot.addr, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    rSlot.size = 8; rSlot.live = true;
    if (mach_vm_write(task, rSlot.addr, (vm_offset_t)&sentinel, 8) != KERN_SUCCESS) { ret = -7; goto out; }

    w = 0;
    emit_mov_imm64(&shellcode[w], 16, (uint64_t)dlopen_addr); w += 4;
    emit_mov_imm64(&shellcode[w], 0,  (uint64_t)rPath.addr);   w += 4;
    shellcode[w++] = 0xD2800041u;
    shellcode[w++] = 0xD63F0200u;
    emit_mov_imm64(&shellcode[w], 17, (uint64_t)rSlot.addr);   w += 4;
    shellcode[w++] = 0xF9000220u;
    shellcode[w++] = 0x14000000u;
    sc_len = (size_t)w * sizeof(uint32_t);
    park_pc_offset = (uint64_t)(sc_len - sizeof(uint32_t));

    if (mach_vm_allocate(task, &rSc.addr, sc_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -8; goto out; }
    rSc.size = sc_len; rSc.live = true;
    if (mach_vm_write(task, rSc.addr, (vm_offset_t)shellcode, (mach_msg_type_number_t)sc_len) != KERN_SUCCESS) { ret = -9; goto out; }
    if (mach_vm_protect(task, rSc.addr, sc_len, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) { ret = -10; goto out; }

    if (mach_vm_allocate(task, &rStack.addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -11; goto out; }
    rStack.size = stack_size; rStack.live = true;
    if (mach_vm_protect(task, rStack.addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -12; goto out; }

    state.__pc = rSc.addr;
    state.__sp = rStack.addr + stack_size - 64;
    kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) { thread = MACH_PORT_NULL; ret = -13; goto out; }

    for (int i = 0; i < 500; ++i) {
        usleep(20000);
        uint64_t cur = kSlotSentinel;
        mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(task, rSlot.addr, 8, (mach_vm_address_t)(uintptr_t)&cur, &got) == KERN_SUCCESS && got == 8) {
            if (cur != kSlotSentinel) { dlopen_result = cur; dlopen_ran = 1; break; }
        }
    }

    tc = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&ts, &tc) == KERN_SUCCESS) {
        if (ts.__pc >= rSc.addr && (ts.__pc - rSc.addr) == park_pc_offset) parked = 1;
    }

    if (parked) {
        tkr = thread_terminate(thread);
        if (tkr == KERN_SUCCESS) thread_confirmed_dead = 1;
    }

    if (dlopen_ran) {
        if (dlopen_result == 0) ret = -15;
        else ret = thread_confirmed_dead ? 0 : -16;
    } else {
        ret = -14;
    }

out:
    if (thread != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), thread);

    // cleanup — 3 caminhos, agora cobrindo o early-exit também:
    //  (A) thread == MACH_PORT_NULL: nunca houve thread; libera tudo, sem risco.
    //      cobre -1..-13 e qualquer bail antes do thread_create_running.
    //  (B) thread_confirmed_dead: matou parkeada, ninguém usa, libera tudo.
    //  (C) dlopen_ran mas thread viva: path e slot já consumidos, libera os dois;
    //      sc e stack FICAM (thread viva parkeada dentro).
    //  (D) dlopen_ran == 0 e thread viva: thread pode estar em dlopen, NÃO libera.
    if (task != MACH_PORT_NULL) {
        if (thread == MACH_PORT_NULL || thread_confirmed_dead) {
            free_region(task, rPath);
            free_region(task, rSlot);
            free_region(task, rSc);
            free_region(task, rStack);
        } else if (dlopen_ran) {
            free_region(task, rPath);
            free_region(task, rSlot);
        }
        mach_port_deallocate(mach_task_self(), task);
    }
    return ret;
}