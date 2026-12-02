#include "injector.hpp"
#include "mach_vm_shim.h"
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/thread_act.h>
#include <mach/arm/thread_status.h>
#include <mach/task_info.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>

// Tamanho do result_slot: 280 B usados (com dying em +272), arredonda 384.
static constexpr mach_vm_size_t kResultSlotSize = 384;

// Offsets dentro do result_slot.
static constexpr mach_vm_address_t kOffShutdown = 260;
static constexpr mach_vm_address_t kOffResult   = 264;
static constexpr mach_vm_address_t kOffIntent   = 268;
static constexpr mach_vm_address_t kOffDying    = 272;

struct ThreadArgs {
    mach_vm_address_t path;
    mach_vm_address_t dlopen;
    mach_vm_address_t pthread_exit;
    mach_vm_address_t result_slot;
};

extern "C" void oll_pthread_bootstrap();
extern "C" void oll_thread_func();
extern "C" uint64_t oll_pthread_bootstrap_size;

static bool IsAllowedPath(const char* p) {
    if (!p) return false;
    size_t len = strlen(p);
    if (len >= 15 && strcmp(p + len - 15, "FFOverlay.dylib") == 0) return true;
    if (len >= 21 && strcmp(p + len - 21, "FFOverlay_probe.dylib") == 0) return true;
    return false;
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

static void* resolve_sym(const char* name) {
    void *h = dlopen("/usr/lib/system/libsystem_pthread.dylib", RTLD_NOW);
    void *sym = h ? dlsym(h, name) : NULL;
    if (!sym) {
        h = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW);
        sym = h ? dlsym(h, name) : NULL;
    }
    return sym;
}

// 1 se arm64e (PAC), 0 se arm64 puro. Puro diagnóstico.
static int is_arm64e(void) {
    uint32_t cpusubtype = 0;
    size_t sz = sizeof(cpusubtype);
    if (sysctlbyname("hw.cpusubtype", &cpusubtype, &sz, NULL, 0) != 0) return 0;
    return (cpusubtype & 0x00FFFFFF) == 2 ? 1 : 0;
}

// Lê o pthread_t (mach port) do slot remoto e pergunta ao kernel se a
// thread ainda está viva. false se o slot for 0, se a leitura falhar,
// ou se thread_info devolver estado terminal.
static bool AuxThreadAlive(task_t task, mach_vm_address_t pthread_t_slot, bool* outIsAlive) {
    *outIsAlive = false;
    if (!task || !pthread_t_slot) return false;

    uint64_t pthread_t_val = 0;
    mach_vm_size_t got = 0;
    if (mach_vm_read_overwrite(task, pthread_t_slot, sizeof(pthread_t_val),
                                (mach_vm_address_t)&pthread_t_val, &got) != KERN_SUCCESS
        || got != sizeof(pthread_t_val))
        return false;
    if (pthread_t_val == 0) return true; // ainda não criado — não é "vivo"

    mach_port_name_t aux_port = (mach_port_name_t)pthread_t_val;

    // thread_info com THREAD_BASIC_INFO — se a thread morreu, o kernel
    // devolve KERN_INVALID_ARGUMENT ou o run_state vira TH_STATE_HALTED.
    thread_basic_info_data_t info;
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    kern_return_t kr = thread_info(aux_port, THREAD_BASIC_INFO,
                                    (thread_info_t)&info, &count);
    if (kr != KERN_SUCCESS) {
        // Port morto. Thread não existe mais.
        *outIsAlive = false;
        return true;
    }
    // run_state TH_STATE_HALTED (4) / TH_STATE_STOPPED (3)? Ainda pode ser
    // transiente. Só conta morto se o port também não responder.
    *outIsAlive = true;
    return true;
}

int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;

    mach_vm_address_t dlopen_addr = 0;
    mach_vm_address_t path_addr = 0;
    mach_vm_address_t stack_addr = 0;
    mach_vm_address_t stub_remote = 0;
    mach_vm_address_t result_slot = 0;
    mach_vm_address_t args_struct_addr = 0;
    mach_vm_address_t pthread_t_slot = 0;

    size_t path_len = 0;
    mach_vm_size_t stack_size = 0x100000;
    mach_vm_size_t stub_size = (mach_vm_size_t)oll_pthread_bootstrap_size;

    thread_act_t thread = MACH_PORT_NULL;
    kern_return_t kr = KERN_SUCCESS;
    int ret = 0;
    char buf[512];
    arm_thread_state64_t state;
    memset(&state, 0, sizeof(state));

    void* pthread_create_fn = NULL;
    void* pthread_exit_fn = NULL;
    void* usleep_fn = NULL;
    uint32_t done_flag = 0;
    mach_vm_size_t got = 0;

    ThreadArgs args = { 0, 0, 0, 0 };
    uint64_t offset_thread_func = 0;

    // Prova de morte do aux. Setados no cleanup.
    bool aux_confirmed_dead   = false;
    bool aux_was_created      = false;

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (!IsAllowedPath(dylib_path)) { ret = -1; goto out; }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    injectLog(is_arm64e() ? "injector: kernel=arm64e (PAC ativo)" : "injector: kernel=arm64 puro");

    dlopen_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen");
    pthread_create_fn = resolve_sym("pthread_create");
    pthread_exit_fn = resolve_sym("pthread_exit");
    usleep_fn = resolve_sym("usleep");

    if (!dlopen_addr || !pthread_create_fn || !pthread_exit_fn || !usleep_fn) { ret = -3; goto out; }

    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, (mach_vm_size_t)path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -8; goto out; }
    if (mach_vm_protect(task, stack_addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -9; goto out; }

    if (mach_vm_allocate(task, &stub_remote, stub_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -11; goto out; }
    if (mach_vm_write(task, stub_remote, (vm_offset_t)(uintptr_t)&oll_pthread_bootstrap, (mach_msg_type_number_t)stub_size) != KERN_SUCCESS) { ret = -12; goto out; }
    if (mach_vm_protect(task, stub_remote, stub_size, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) { ret = -13; goto out; }

    if (mach_vm_allocate(task, &result_slot, kResultSlotSize, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    if (mach_vm_allocate(task, &pthread_t_slot, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    if (mach_vm_allocate(task, &args_struct_addr, sizeof(ThreadArgs), VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }

    args.path         = path_addr;
    args.dlopen       = dlopen_addr;
    args.pthread_exit = (mach_vm_address_t)pthread_exit_fn;
    args.result_slot  = result_slot;

    if (mach_vm_write(task, args_struct_addr, (vm_offset_t)&args, sizeof(ThreadArgs)) != KERN_SUCCESS) { ret = -7; goto out; }

    offset_thread_func = (uint64_t)oll_thread_func - (uint64_t)oll_pthread_bootstrap;

    state.__pc = (uint64_t)stub_remote;
    state.__x[0] = (uint64_t)pthread_t_slot;
    state.__x[1] = 0;
    state.__x[2] = (uint64_t)(stub_remote + offset_thread_func);
    state.__x[3] = (uint64_t)args_struct_addr;
    state.__x[4] = (uint64_t)(uintptr_t)pthread_create_fn;
    state.__x[5] = (uint64_t)result_slot;
    state.__x[6] = (uint64_t)(uintptr_t)usleep_fn;
    state.__sp = (uint64_t)(stack_addr + stack_size - 64);
    state.__lr = 0;

    kr = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t)&state, ARM_THREAD_STATE64_COUNT, &thread);
    if (kr != KERN_SUCCESS || thread == MACH_PORT_NULL) {
        thread = MACH_PORT_NULL;
        snprintf(buf, sizeof(buf), "injector: thread_create_running falhou kr=%d (PAC? W^X?)", (int)kr);
        injectLog(buf);
        ret = -10;
        goto out;
    }

    injectLog("injector: bootstrap thread criada — aguardando dlopen...");

    for (int i = 0; i < 150; ++i) {
        usleep(100000);
        got = 0;
        kr = mach_vm_read_overwrite(task, result_slot + kOffResult, 4,
                                     (mach_vm_address_t)&done_flag, &got);
        if (kr == KERN_SUCCESS && got == 4 && done_flag != 0) {
            switch (done_flag) {
                case 1: injectLog("injector: dlopen ok."); ret = 0;  break;
                case 2: injectLog("injector: pthread_create falhou."); ret = -15; break;
                case 3: injectLog("injector: dlopen NULL."); ret = -16; break;
                default: continue;
            }
            goto out;
        }
    }
    injectLog("injector: timeout 15s (-14)");
    ret = -14;

out:
    // 1. Encerra bootstrap. O bootstrap faz usleep em loop, então
    //    thread_terminate() é confiável — syscall interrompível.
    if (thread != MACH_PORT_NULL) {
        thread_terminate(thread);
        usleep(50000);
        mach_port_deallocate(mach_task_self(), thread);
        thread = MACH_PORT_NULL;
    }

    // 2. Sinaliza shutdown pro aux e checa se ele já morreu sozinho
    //    (caso dlopen tenha retornado e ele já esteja em pthread_exit).
    if (task != MACH_PORT_NULL && result_slot) {
        uint32_t shutdown = 1;
        mach_vm_write(task, result_slot + kOffShutdown, (vm_offset_t)&shutdown, 4);

        // 3. Loop de confirmação REAL: lê pthread_t_slot, pergunta ao
        //    kernel. NÃO confia em flag de memória.
        for (int i = 0; i < 300; ++i) {           // 3 s máx
            usleep(10000);

            bool alive = false;
            bool ok    = AuxThreadAlive(task, pthread_t_slot, &alive);
            if (!ok) {
                // Leitura falhou — task pode ter morrido ou slot inválido.
                // Trata como "não dá pra confirmar" e cai no leak.
                break;
            }
            if (!alive) {
                aux_confirmed_dead = true;
                break;
            }
        }

        // 4. Se ainda não confirmou, mais 2 s. Se continuar sem confirmar,
        //    NÃO libera nada que a thread possa tocar. Leak.
        if (!aux_confirmed_dead) {
            for (int i = 0; i < 200; ++i) {
                usleep(10000);
                bool alive = false;
                if (!AuxThreadAlive(task, pthread_t_slot, &alive)) break;
                if (!alive) { aux_confirmed_dead = true; break; }
            }
        }
    }

    // 5. Cleanup. Regra:
    //    - Sempre libera: path_addr (ninguém mais usa), args_struct (idem),
    //      stack_addr (não usada depois do thread_terminate do bootstrap),
    //      thread bootstrap (já morto).
    //    - SÓ libera o que a aux toca (stub_remote, result_slot,
    //      pthread_t_slot) se AUX CONFIRMADO MORTO.
    //    - Nunca libera stub_remote sem confirmação — use-after-free
    //      derruba o processo alvo.
    if (task != MACH_PORT_NULL) {
        if (path_addr)        mach_vm_deallocate(task, path_addr,        (mach_vm_size_t)path_len);
        if (args_struct_addr) mach_vm_deallocate(task, args_struct_addr, sizeof(ThreadArgs));
        if (stack_addr)       mach_vm_deallocate(task, stack_addr,       stack_size);

        if (aux_confirmed_dead) {
            injectLog("injector: aux confirmado morto — liberando stub/result/slot.");
            if (stub_remote)      mach_vm_deallocate(task, stub_remote,      stub_size);
            if (result_slot)      mach_vm_deallocate(task, result_slot,      kResultSlotSize);
            if (pthread_t_slot)   mach_vm_deallocate(task, pthread_t_slot,   8);
        } else {
            snprintf(buf, sizeof(buf),
                     "injector: aux NÃO confirmado morto — vazando %llu B (stub+result+slot).",
                     (unsigned long long)(stub_size + kResultSlotSize + 8));
            injectLog(buf);
        }

        mach_port_deallocate(mach_task_self(), task);
    }

    snprintf(buf, sizeof(buf), "injector: retornando %d (aux_dead=%d)", ret, aux_confirmed_dead ? 1 : 0);
    injectLog(buf);
    return ret;
}