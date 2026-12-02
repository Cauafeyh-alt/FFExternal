.text
    .align 4
    .global _oll_pthread_bootstrap
    .global _oll_thread_func
    .global _oll_pthread_bootstrap_end
    .global _oll_pthread_bootstrap_size

// Layout de result_slot (384 B alocado, só 280 usados):
//   +0..+255  reservado (pthread_t do aux vai em pthread_t_slot, não aqui)
//   +260      shutdown    (injetor escreve 1 → aux sai)
//   +264      result      0=pendente 1=dlopen ok 2=pc falhou 3=dlopen null
//   +268      intent      4 = aux vai chamar pthread_exit (intenção)
//   +272      dying       7 = escrevendo ANTES do pthread_exit, kernel pode ver
//
// O injetor NÃO confia em dying=7 como prova de morte — só como
// "aux começou a sair". Prova de morte = thread_info() no aux port.

// x0 = pthread_t slot, x1 = NULL, x2 = thread_func, x3 = args_struct,
// x4 = pthread_create, x5 = result_slot, x6 = usleep
_oll_pthread_bootstrap:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x30, [sp, #-16]!

    mov     x19, x4
    mov     x20, x5
    mov     x21, x6

    blr     x19              // pthread_create(&slot, NULL, func, args)
    cbnz    w0, set_fail

    b       park

set_fail:
    mov     w0, #2
    str     w0, [x20, #264]

park:
    movz    w0, #0x86A0
    movk    w0, #0x1, lsl #16
    blr     x21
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

    mov     x0, x19
    mov     w1, #2               // RTLD_NOW
    blr     x20

    cbz     x0, dlopen_fail

    mov     w1, #1
    str     w1, [x22, #264]      // flag = 1
    b       wait_exit

dlopen_fail:
    mov     w1, #3
    str     w1, [x22, #264]

wait_exit:
    ldr     w2, [x22, #260]
    cbnz    w2, do_exit
    mov     w0, #0xC350
    blr     x21
    b       wait_exit

do_exit:
    // 1. intent=4 — só sinaliza intenção. Não é prova de morte.
    mov     w3, #4
    str     w3, [x22, #268]
    dmb     ish

    // 2. dying=7 — mais perto ainda, mas AINDA não é morte.
    //    Some só quando a thread for de fato desalocada pelo kernel.
    mov     w4, #7
    str     w4, [x22, #272]
    dmb     ish

    // 3. Sai.
    mov     x0, #0
    blr     x21
    // (nunca chega)

    ldp     x29, x30, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

_oll_pthread_bootstrap_end:
    .data
    .align 3
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)