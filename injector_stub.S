    .text
    .align 4
    .global _oll_pthread_bootstrap
    .private_extern _oll_pthread_bootstrap
    .global _oll_pthread_bootstrap_end
    .private_extern _oll_pthread_bootstrap_end
    .global _oll_pthread_bootstrap_size
    .private_extern _oll_pthread_bootstrap_size

_oll_pthread_bootstrap:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    mov     x19, x1                 // path
    mov     x21, x3                 // dlopen
    mov     x22, x4                 // pause
    mov     x23, x5                 // dlopen_result_slot

    // x0 JÁ CONTÉM a _pthread struct (vindo do injetor)
    blr     x2                      // _pthread_set_self

    mov     x0, x19
    mov     w1, #2                  // RTLD_NOW
    blr     x21                     // dlopen(path, RTLD_NOW)

    str     x0, [x23]               // salva o retorno do dlopen no slot!

    blr     x22                     // pause()
    
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret
_oll_pthread_bootstrap_end:

    .data
    .align 3
    .global _oll_pthread_bootstrap_size
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)