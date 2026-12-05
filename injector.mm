#include "injector.hpp"
#include "mach_vm_shim.h"
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/thread_act.h>
#include <mach/thread_info.h>
#include <mach/arm/thread_status.h>
#include <mach/task_info.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <dlfcn.h>
#include <chrono>

static constexpr mach_vm_size_t kResultSlotSize = 384;
static constexpr mach_vm_address_t kOffShutdown = 260;
static constexpr mach_vm_address_t kOffResult   = 264;
static constexpr mach_vm_address_t kOffDying    = 272;

static constexpr thread_flavor_t kThreadIdentifierInfo = THREAD_IDENTIFIER_INFO;

struct ThreadArgs {
    mach_vm_address_t path;
    mach_vm_address_t dlopen;
    mach_vm_address_t pthread_exit;
    mach_vm_address_t result_slot;
    mach_vm_address_t usleep_fn;
    mach_vm_address_t mach_thread_self_fn;
    mach_vm_address_t thread_info_fn;
    mach_vm_address_t self_thread_id_slot;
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
    if (!f) return;
    fprintf(f, "%s\n", msg ? msg : "(null)");
    fflush(f);
    fclose(f);
}

static pid_t find_pid(const char* name) {
    if (!name || !*name) return -1;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc*)malloc(size);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) { free(procs); return -1; }
    size_t n = size / sizeof(struct kinfo_proc);
    pid_t self = getpid();

    pid_t exact = -1;
    pid_t substr = -1;
    int substrCount = 0;

    for (size_t i = 0; i < n; ++i) {
        const char* nm = procs[i].kp_proc.p_comm;
        if (!nm) continue;
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid == self) continue;
        if (strcmp(nm, name) == 0 && exact < 0) {
            exact = pid;
        } else if (strstr(nm, name)) {
            if (substr < 0) substr = pid;
            substrCount++;
        }
    }
    free(procs);

    if (exact > 0) return exact;
    if (substrCount == 1 && substr > 0) return substr;
    return -1;
}

static void* resolve_sym(const char* name) {
    if (!name) return NULL;
    void *h = dlopen("/usr/lib/system/libsystem_pthread.dylib", RTLD_NOW);
    void *sym = h ? dlsym(h, name) : NULL;
    if (!sym) {
        h = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOW);
        sym = h ? dlsym(h, name) : NULL;
    }
    if (sym) dlclose(h);
    return sym;
}

static void* resolve_kernel_sym(const char* name) {
    if (!name) return NULL;
    void *h = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOW);
    void *sym = h ? dlsym(h, name) : NULL;
    if (!sym) {
        sym = dlsym(RTLD_DEFAULT, name);
    }
    return sym;
}

static bool AuxDying(task_t task, mach_vm_address_t result_slot) {
    if (!task || !result_slot) return false;
    uint32_t dying = 0;
    mach_vm_size_t got = 0;
    if (mach_vm_read_overwrite(task, result_slot + kOffDying, 4,
                                (mach_vm_address_t)&dying, &got) != KERN_SUCCESS
        || got != 4)
        return false;
    return dying == 7;
}

static bool GetThreadCount(task_t task, natural_t& count_out) {
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    kern_return_t kr = task_threads(task, &threads, &count);
    if (kr != KERN_SUCCESS) return false;
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        if (threads[i] != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
    }
    if (threads) {
        mach_vm_deallocate(mach_task_self(),
                           (mach_vm_address_t)(uintptr_t)threads,
                           (mach_vm_size_t)count * sizeof(thread_act_t));
    }
    count_out = (natural_t)count;
    return true;
}

static bool ConfirmAuxDead(task_t task,
                           mach_vm_address_t self_thread_id_slot,
                           natural_t baseline_count,
                           bool baseline_valid,
                           int timeout_ms) {
    if (task == MACH_PORT_NULL || !self_thread_id_slot) return false;
    if (!baseline_valid) return false;

    auto start = std::chrono::steady_clock::now();
    auto deadline = start + std::chrono::milliseconds(timeout_ms);
    int consecutive_ok = 0;
    const int kNeededConsecutive = 2;

    while (true) {
        uint64_t self_tid = 0;
        mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(task, self_thread_id_slot, 8,
                                    (mach_vm_address_t)&self_tid, &got) != KERN_SUCCESS
            || got != 8 || self_tid == 0) {
            consecutive_ok = 0;
        } else {
            bool found = false;
            natural_t live_count = 0;
            bool count_ok_now = false;

            thread_act_array_t threads = nullptr;
            mach_msg_type_number_t count = 0;
            if (task_threads(task, &threads, &count) == KERN_SUCCESS && threads) {
                live_count = (natural_t)count;
                count_ok_now = (live_count <= baseline_count);
                for (mach_msg_type_number_t i = 0; i < count; ++i) {
                    if (threads[i] != MACH_PORT_NULL) {
                        struct thread_identifier_info ti;
                        memset(&ti, 0, sizeof(ti));
                        mach_msg_type_number_t ti_cnt = THREAD_IDENTIFIER_INFO_COUNT;
                        if (thread_info(threads[i], kThreadIdentifierInfo,
                                        (thread_info_t)&ti, &ti_cnt) == KERN_SUCCESS) {
                            if (ti.thread_id == self_tid) found = true;
                        }
                        mach_port_deallocate(mach_task_self(), threads[i]);
                    }
                }
                mach_vm_deallocate(mach_task_self(),
                                   (mach_vm_address_t)(uintptr_t)threads,
                                   (mach_vm_size_t)count * sizeof(thread_act_t));
            }

            if (!found && count_ok_now) {
                consecutive_ok++;
                if (consecutive_ok >= kNeededConsecutive) return true;
            } else {
                consecutive_ok = 0;
            }
        }

        if (std::chrono::steady_clock::now() >= deadline) return false;
        usleep(50000);
    }
}

int oll_inject(const char* target_proc, const char* dylib_path) {
    pid_t pid = -1;
    task_t task = MACH_PORT_NULL;

    // v9.4: allocation + lifecycle tracking separado.
    // - *_ok flags: alloc sucedeu, precisa de free no out:
    // - bootstrap_created: thread_create_running retornou OK com port != NULL
    // - bootstrap_terminated: thread_terminate retornou KERN_SUCCESS
    // - aux_never_ran: pthread_create dentro do target falhou (ret == -15)
    // - aux_confirmed_dead: ConfirmAuxDead via thread_id retornou true
    //
    // Regras de free (fix dos dois CRÍTICOS do audit):
    //   stack, stub  -> livre se !bootstrap_created || bootstrap_terminated
    //   path, args, result, pthread_t_slot, self_tid
    //               -> livre se aux_never_ran || aux_confirmed_dead || !bootstrap_created
    bool path_ok            = false;
    bool stack_ok           = false;
    bool stub_remote_ok     = false;
    bool result_slot_ok     = false;
    bool pthread_t_slot_ok  = false;
    bool self_tid_slot_ok   = false;
    bool args_struct_ok     = false;
    bool bootstrap_created  = false;
    bool bootstrap_terminated = false;

    mach_vm_address_t dlopen_addr = 0;
    mach_vm_address_t path_addr = 0;
    mach_vm_address_t stack_addr = 0;
    mach_vm_address_t stub_remote = 0;
    mach_vm_address_t result_slot = 0;
    mach_vm_address_t args_struct_addr = 0;
    mach_vm_address_t pthread_t_slot = 0;
    mach_vm_address_t self_thread_id_slot = 0;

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
    void* mach_thread_self_fn = NULL;
    void* thread_info_fn = NULL;
    uint32_t done_flag = 0;
    mach_vm_size_t got = 0;

    ThreadArgs args;
    memset(&args, 0, sizeof(args));
    uint64_t offset_thread_func = 0;

    bool aux_dying_observed = false;
    bool aux_confirmed_dead = false;
    bool aux_never_ran = false;
    natural_t n_baseline = 0;
    bool n_baseline_valid = false;

    if (!target_proc || !dylib_path) { ret = -1; goto out; }
    if (dylib_path[0] != '/')       { ret = -1; goto out; }
    if (!IsAllowedPath(dylib_path)) { ret = -1; goto out; }

    pid = find_pid(target_proc);
    if (pid <= 0 || pid == getpid()) { ret = -1; goto out; }

    if (task_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS || task == MACH_PORT_NULL) {
        task = MACH_PORT_NULL; ret = -2; goto out;
    }

    injectLog("injector: task_for_pid ok");

    dlopen_addr = (mach_vm_address_t)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen");
    pthread_create_fn    = resolve_sym("pthread_create");
    pthread_exit_fn      = resolve_sym("pthread_exit");
    usleep_fn            = resolve_sym("usleep");
    mach_thread_self_fn  = resolve_kernel_sym("mach_thread_self");
    thread_info_fn       = resolve_kernel_sym("thread_info");

    if (!dlopen_addr || !pthread_create_fn || !pthread_exit_fn || !usleep_fn
        || !mach_thread_self_fn || !thread_info_fn) { ret = -3; goto out; }

    path_len = strlen(dylib_path) + 1;
    if (mach_vm_allocate(task, &path_addr, (mach_vm_size_t)path_len, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -4; goto out; }
    path_ok = true;
    if (mach_vm_write(task, path_addr, (vm_offset_t)dylib_path, (mach_msg_type_number_t)path_len) != KERN_SUCCESS) { ret = -5; goto out; }

    if (mach_vm_allocate(task, &stack_addr, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -8; goto out; }
    stack_ok = true;
    if (mach_vm_protect(task, stack_addr, stack_size, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) { ret = -9; goto out; }

    if (mach_vm_allocate(task, &stub_remote, stub_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -11; goto out; }
    stub_remote_ok = true;
    if (mach_vm_write(task, stub_remote, (vm_offset_t)(uintptr_t)&oll_pthread_bootstrap, (mach_msg_type_number_t)stub_size) != KERN_SUCCESS) { ret = -12; goto out; }
    if (mach_vm_protect(task, stub_remote, stub_size, false, VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) { ret = -13; goto out; }

    if (mach_vm_allocate(task, &result_slot, kResultSlotSize, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    result_slot_ok = true;
    if (mach_vm_allocate(task, &pthread_t_slot, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    pthread_t_slot_ok = true;
    if (mach_vm_allocate(task, &self_thread_id_slot, 8, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    self_tid_slot_ok = true;
    if (mach_vm_allocate(task, &args_struct_addr, sizeof(ThreadArgs), VM_FLAGS_ANYWHERE) != KERN_SUCCESS) { ret = -6; goto out; }
    args_struct_ok = true;

    args.path                 = path_addr;
    args.dlopen               = dlopen_addr;
    args.pthread_exit         = (mach_vm_address_t)pthread_exit_fn;
    args.result_slot          = result_slot;
    args.usleep_fn            = (mach_vm_address_t)(uintptr_t)usleep_fn;
    args.mach_thread_self_fn  = (mach_vm_address_t)(uintptr_t)mach_thread_self_fn;
    args.thread_info_fn       = (mach_vm_address_t)(uintptr_t)thread_info_fn;
    args.self_thread_id_slot  = self_thread_id_slot;

    if (mach_vm_write(task, args_struct_addr, (vm_offset_t)&args, sizeof(ThreadArgs)) != KERN_SUCCESS) { ret = -7; goto out; }

    n_baseline_valid = GetThreadCount(task, n_baseline);
    if (n_baseline_valid) {
        snprintf(buf, sizeof(buf), "injector: baseline threads=%u", (unsigned)n_baseline);
        injectLog(buf);
    }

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
        snprintf(buf, sizeof(buf), "injector: thread_create_running falhou kr=%d", (int)kr);
        injectLog(buf);
        ret = -10;
        goto out;
    }
    bootstrap_created = true;

    injectLog("injector: bootstrap criada, aguardando result...");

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
    aux_never_ran = (ret == -15);

    if (task != MACH_PORT_NULL && result_slot_ok && !aux_never_ran) {
        if (AuxDying(task, result_slot)) {
            aux_dying_observed = true;
            injectLog("injector: aux já em dying — aguardando grace.");
            usleep(500000);
        }
    }

    if (thread != MACH_PORT_NULL) {
        // v9.4: retry thread_terminate uma vez. Se ainda falhar, NÃO
        // setamos bootstrap_terminated — bootstrap pode estar vivo.
        kern_return_t tk = thread_terminate(thread);
        if (tk != KERN_SUCCESS) {
            usleep(100000);
            tk = thread_terminate(thread);
        }
        if (tk == KERN_SUCCESS) {
            bootstrap_terminated = true;
            injectLog("injector: bootstrap thread_terminate OK.");
        } else {
            snprintf(buf, sizeof(buf), "injector: thread_terminate falhou kr=%d após retry.", (int)tk);
            injectLog(buf);
        }
        usleep(50000);
        mach_port_deallocate(mach_task_self(), thread);
        thread = MACH_PORT_NULL;
    }

    if (!aux_never_ran && task != MACH_PORT_NULL && result_slot_ok && !aux_dying_observed) {
        uint32_t shutdown = 1;
        mach_vm_write(task, result_slot + kOffShutdown, (vm_offset_t)&shutdown, 4);

        for (int i = 0; i < 300; ++i) {
            usleep(10000);
            if (AuxDying(task, result_slot)) {
                aux_dying_observed = true;
                injectLog("injector: aux sinalizou dying após shutdown.");
                usleep(500000);
                break;
            }
        }
        if (!aux_dying_observed) {
            injectLog("injector: aux não sinalizou dying em 3s.");
        }
    }

    if (aux_never_ran) {
        aux_confirmed_dead = true;
        injectLog("injector: pthread_create falhou antes do aux — cleanup total.");
    } else if (task != MACH_PORT_NULL && aux_dying_observed) {
        if (ConfirmAuxDead(task, self_thread_id_slot, n_baseline, n_baseline_valid, 5000)) {
            aux_confirmed_dead = true;
            snprintf(buf, sizeof(buf),
                     "injector: thread_id confirm (kernel-attr match + count<=baseline) baseline=%u.",
                     (unsigned)n_baseline);
            injectLog(buf);
        } else {
            injectLog("injector: thread_id NÃO confirmou morte — conservador, LEAK.");
        }
    } else if (task != MACH_PORT_NULL && !aux_dying_observed) {
        injectLog("injector: dying nunca observado — conservador, LEAK.");
    }

    if (task != MACH_PORT_NULL) {
        // v9.4: dois gates independentes.
        //
        // safe_bootstrap: bootstrap não pode estar executando código do
        // stub nem usando o stack. Só é seguro se:
        //   - bootstrap nunca foi criado (thread_create_running falhou), OU
        //   - thread_terminate retornou KERN_SUCCESS.
        // Não usamos mais thread == MACH_PORT_NULL — o port é
        // deallocado logo após thread_terminate, o que falsearia a checagem.
        bool safe_bootstrap = !bootstrap_created || bootstrap_terminated;

        // safe_aux: aux nunca vai tocar path, args, result, pthread_t_slot,
        // self_tid de novo. Só é seguro se:
        //   - pthread_create dentro do target falhou (aux_never_ran), OU
        //   - ConfirmAuxDead retornou true, OU
        //   - bootstrap nunca foi criado (nada rodou, nada a fazer).
        bool safe_aux = aux_never_ran || aux_confirmed_dead || !bootstrap_created;

        if (safe_aux) {
            if (path_ok)           { mach_vm_deallocate(task, path_addr,           (mach_vm_size_t)path_len); path_ok = false; }
            if (args_struct_ok)    { mach_vm_deallocate(task, args_struct_addr,    sizeof(ThreadArgs));        args_struct_ok = false; }
            if (result_slot_ok)    { mach_vm_deallocate(task, result_slot,         kResultSlotSize);          result_slot_ok = false; }
            if (pthread_t_slot_ok) { mach_vm_deallocate(task, pthread_t_slot,      8);                        pthread_t_slot_ok = false; }
            if (self_tid_slot_ok)  { mach_vm_deallocate(task, self_thread_id_slot, 8);                        self_tid_slot_ok = false; }
        } else {
            snprintf(buf, sizeof(buf),
                     "injector: aux NÃO confirmada morta — VAZANDO path(%d)+args(%d)+result(%d)+pthread_slot(%d)+self_tid(%d).",
                     path_ok, args_struct_ok, result_slot_ok, pthread_t_slot_ok, self_tid_slot_ok);
            injectLog(buf);
        }

        if (safe_bootstrap) {
            if (stack_ok)       { mach_vm_deallocate(task, stack_addr, stack_size); stack_ok = false; }
            // stub_remote é executado por bootstrap (park) E por aux (oll_thread_func).
            // Livre só quando ambos sumiram — mas por segurança o stub é
            // gated em safe_bootstrap && safe_aux.
            if (stub_remote_ok && safe_aux) {
                mach_vm_deallocate(task, stub_remote, stub_size);
                stub_remote_ok = false;
            } else if (stub_remote_ok) {
                injectLog("injector: stub ainda referenciado por aux — VAZANDO stub.");
            }
        } else {
            snprintf(buf, sizeof(buf),
                     "injector: bootstrap não confirmou morte — VAZANDO stack(%d)+stub(%d).",
                     stack_ok, stub_remote_ok);
            injectLog(buf);
        }

        mach_port_deallocate(mach_task_self(), task);
    }

    snprintf(buf, sizeof(buf),
             "injector: retornando %d (bootstrap_created=%d bootstrap_terminated=%d aux_never_ran=%d aux_dead=%d)",
             ret, bootstrap_created, bootstrap_terminated, aux_never_ran, aux_confirmed_dead);
    injectLog(buf);
    return ret;
}