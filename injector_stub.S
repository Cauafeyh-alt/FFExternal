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
    stp     x23, x24, [sp, #-16]!

    // x0 = pthread struct, x1 = path, x2 = set_self, x3 = dlopen, x4 = pthread_exit, x5 = result_slot, x6 = dlerror
    mov     x19, x1                 // path
    mov     x21, x3                 // dlopen
    mov     x22, x4                 // pthread_exit
    mov     x23, x5                 // result_slot
    mov     x24, x6                 // dlerror (salvo em callee-saved)

    blr     x2                      // _pthread_set_self

    mov     x0, x19
    mov     w1, #2                  // RTLD_NOW
    blr     x21                     // dlopen

    str     x0, [x23]               // salva handle do dlopen

    cbnz    x0, set_done_flag       // se handle != 0, pula pro fim

    mov     x0, #0                  // arg pra dlerror
    blr     x24                     // chama dlerror()
    cbz     x0, set_done_flag       // se retornar NULL, pula

    add     x1, x23, #8             // endereço do buffer de erro
    mov     w2, #255                // limite seguro
copy_loop:
    ldrb    w3, [x0], #1
    strb    w3, [x1], #1
    cbz     w3, null_terminate      // se for null, preenche o resto
    subs    w2, w2, #1
    bne     copy_loop
    mov     w3, #0                  // força o null terminator
    strb    w3, [x1], #1

null_terminate:
    nop                             // garante que o \0 já está no buffer

set_done_flag:
    mov     w3, #1
    str     w3, [x23, #264]         // salva o flag de conclusão no offset 264

    mov     x0, #0                  // arg para pthread_exit
    br      x22                     // pthread_exit(0)

    ldp     x23, x24, [sp], #16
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