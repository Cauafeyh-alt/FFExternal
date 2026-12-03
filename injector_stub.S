.text
    .align 4
    .global _oll_pthread_bootstrap
    .global _oll_thread_func
    .global _oll_pthread_bootstrap_end
    .global _oll_pthread_bootstrap_size

// x0 = pthread_t slot, x1 = NULL, x2 = thread_func, x3 = args_struct,
// x4 = pthread_create, x5 = result_slot, x6 = usleep
_oll_pthread_bootstrap:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x30, [sp, #-16]!

    mov     x19, x4
    mov     x20, x5
    mov     x21, x6

    blr     x19              // pthread_create(x0, x1, x2, x3)
    cbnz    w0, set_fail     // se != 0, escreve erro 2

    b       park             // sucesso: mantém o thread vivo, injector mata depois

set_fail:
    mov     w0, #2
    str     w0, [x20, #264]  // result_slot+264 = 2 (pthread_create falhou)

park:
    movz    w0, #0x86A0      // 100_000 us = 100 ms
    movk    w0, #0x1, lsl #16
    blr     x21              // usleep(100000)
    b       park

// x0 = args_struct { path, dlopen, pthread_exit, result_slot }
_oll_thread_func:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x29, [sp, #-16]!
    stp     x30, xzr, [sp, #-16]!
    mov     x29, sp

    ldp     x19, x20, [x0]       // x19=path, x20=dlopen
    ldr     x21, [x0, #16]       // x21=pthread_exit
    ldr     x22, [x0, #24]       // x22=result_slot

    mov     x0, x19
    mov     w1, #2              // RTLD_NOW = 2
    blr     x20

    cbz     x0, dlopen_fail

    mov     w1, #1
    str     w1, [x22, #264]      // result_slot+264 = 1 (ok)
    b       do_exit

dlopen_fail:
    mov     w1, #3
    str     w1, [x22, #264]      // result_slot+264 = 3 (dlopen NULL)

do_exit:
    mov     w3, #4
    str     w3, [x22, #268]      // result_slot+268 = intent 4
    dmb     ish

    mov     w4, #7
    str     w4, [x22, #272]      // result_slot+272 = dying 7
    dmb     ish

    mov     x0, #0
    blr     x21                  // pthread_exit(NULL) — não retorna

    // inalcançável
    ldp     x30, xzr, [sp], #16
    ldp     x23, x29, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

_oll_pthread_bootstrap_end:
    .data
    .align 3
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)