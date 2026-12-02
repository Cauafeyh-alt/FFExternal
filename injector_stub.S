    .text
    .align 4
    .global _oll_pthread_bootstrap
    .private_extern _oll_pthread_bootstrap
    .global _oll_thread_func
    .private_extern _oll_thread_func
    .global _oll_pthread_bootstrap_end
    .private_extern _oll_pthread_bootstrap_end
    .global _oll_pthread_bootstrap_size
    .private_extern _oll_pthread_bootstrap_size

// x0 = pthread_t slot, x1 = NULL, x2 = thread_func, x3 = args_struct,
// x4 = pthread_create, x5 = result_slot, x6 = usleep
_oll_pthread_bootstrap:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x30, [sp, #-16]!

    mov     x19, x4          // pthread_create
    mov     x20, x5          // result_slot
    mov     x21, x6          // usleep

    blr     x19              // pthread_create(...)
    cbnz    w0, set_fail

    b       park

set_fail:
    mov     w0, #2
    str     w0, [x20, #264]  // flag = 2 (pthread_create falhou)

park:
    // Bootstrap park. 100000 = 0x186A0 → movz + movk.
    // Será morto por thread_terminate() do injetor.
    movz    w0, #0x86A0
    movk    w0, #0x1, lsl #16
    blr     x21              // usleep
    b       park

// x0 = args_struct { path, dlopen, pthread_exit, result_slot }
_oll_thread_func:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp

    ldp     x19, x20, [x0]       // x19 = path, x20 = dlopen
    ldr     x21, [x0, #16]       // x21 = pthread_exit
    ldr     x22, [x0, #24]       // x22 = result_slot

    mov     x0, x19              // path
    mov     w1, #2               // RTLD_NOW
    blr     x20                  // dlopen

    cbz     x0, dlopen_fail

    mov     w1, #1
    str     w1, [x22, #264]      // flag = 1 (dlopen ok)
    b       wait_exit

dlopen_fail:
    mov     w1, #3
    str     w1, [x22, #264]      // flag = 3 (dlopen NULL)

// Loop de 50 ms: checa shutdown_flag @ +260.
// Quando = 1, cai em do_exit.
wait_exit:
    ldr     w2, [x22, #260]
    cbnz    w2, do_exit
    mov     w0, #0xC350              // 50000 (50 ms)
    blr     x21
    b       wait_exit

do_exit:
    // 1. Escreve finished_flag @ +268 ANTES de chamar pthread_exit.
    //    O injetor polla esse flag. Sem ele, não há prova de morte.
    mov     w3, #4
    str     w3, [x22, #268]
    dmb     ish                      // garante visibilidade ao injetor

    // 2. Sai. pthread_exit retorna ao pool e libera stack do pthread.
    mov     x0, #0
    blr     x21
    // (nunca chega aqui)

    ldp     x29, x30, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

_oll_pthread_bootstrap_end:
    .data
    .align 3
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)