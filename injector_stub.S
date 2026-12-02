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

_oll_pthread_bootstrap:
    // x0 = pthread_t slot, x1 = NULL, x2 = thread_func, x3 = args_struct, x4 = pthread_create, x5 = result_slot, x6 = pause
    stp     x19, x20, [sp, #-16]!
    stp     x21, x30, [sp, #-16]!

    mov     x19, x4         // pthread_create
    mov     x20, x5         // result_slot
    mov     x21, x6         // pause

    blr     x19             // pthread_create(...)
    cbnz    w0, set_fail

    mov     w0, #1
    str     w0, [x20, #264] // flag = 1 (sucesso)
    b       park

set_fail:
    mov     w0, #2
    str     w0, [x20, #264] // flag = 2 (falha)

park:
    blr     x21             // pause()
    b       park            // loop

_oll_thread_func:
    // x0 = args_struct { path, dlopen, pthread_exit }
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp

    ldp     x19, x20, [x0]   // x19 = path, x20 = dlopen
    ldr     x21, [x0, #16]   // x21 = pthread_exit

    mov     x0, x19          // path
    mov     w1, #2           // RTLD_NOW
    blr     x20              // dlopen

    mov     x0, #0
    blr     x21              // pthread_exit

    ldp     x29, x30, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

_oll_pthread_bootstrap_end:
    .data
    .align 3
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)