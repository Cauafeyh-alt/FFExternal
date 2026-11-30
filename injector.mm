#include "injector.hpp"
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <mach-o/dyld_images.h>
#include <sys/sysctl.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>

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

    // 1. Achar o dlopen no processo remoto (usando dyld_images)
    // Para simplificar, a gente usa o dlopen do próprio processo.
    // O iOS compartilha o cache de bibliotecas do sistema (dyld shared cache), 
    // então o endereço do dlopen é o mesmo em todos os processos.
    mach_vm_address_t dlopen_addr = (mach_vm_address_t)(uintptr_t)&dlopen;
    if (!dlopen_addr) return -3;

    // 2. Alocar memória para o caminho da dylib (RW)
    mach_vm_address_t path_addr = 0;
    size_t path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -4;
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) return -5;

    // 3. Alocar memória para o shellcode (RW -> RX)
    // ARM64 Shellcode:
    // ldr x16, #16 (dlopen addr)
    // adr x0, #16 (path addr)
    // mov x1, #2 (RTLD_NOW)
    // blr x16
    // ret
    uint32_t shellcode[] = {
        0x58000090, // ldr x16, #16
        0x10000080, // adr x0, #16
        0xD2800041, // mov x1, #2
        0xD63F0200, // blr x16
        0xD65F03C0, // ret
        0x00000000, // padding
        0x00000000, // padding
        (uint32_t)(dlopen_addr & 0xFFFFFFFF), (uint32_t)(dlopen_addr >> 32), // dlopen addr
        (uint32_t)(path_addr & 0xFFFFFFFF),   (uint32_t)(path_addr >> 32)    // path addr
    };
    size_t sc_len = sizeof(shellcode);

    mach_vm_address_t sc_addr = 0;
    if (mach_vm_allocate(task, &sc_addr, sc_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -6;
    if (mach_vm_write(task, sc_addr, (vm_offset_t)shellcode, (mach_msg_type_number_t)sc_len) != KERN_SUCCESS) return -8;
    
    // Protege o shellcode como Read + Execute
    if (mach_vm_protect(task, sc_addr, sc_len, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) return -9;

    // 4. Alocar memória para a pilha da thread (RW) - SEPARADO DO CÓDIGO
    mach_vm_address_t stack_addr = 0;
    size_t stack_size = 0x100000; // 1MB de pilha (suficiente para dlopen)
    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -10;
    
    // 5. Criar a thread remota
    arm_thread_state64_t state = {0};
    state.__pc = sc_addr;
    state.__sp = stack_addr + stack_size - 16; // Pilha cresce pra baixo, alinha em 16 bytes
    state.__lr = 0;

    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    
    if (kr != KERN_SUCCESS) return -11;
    
    // Opcional: esperar a thread terminar (ou não, pra não travar o app)
    // thread_suspend(thread); 
    // mach_port_deallocate(mach_task_self(), thread);

    return 0;
}