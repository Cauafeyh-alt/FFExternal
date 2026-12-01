// injector_stub.S — bootstrap de thread crua para dlopen remoto.
// Chamado por thread_create_running em injector.mm.
// Sequência: _pthread_set_self -> dlopen -> pause.
// Assinatura:
//   void oll_pthread_bootstrap(void *path, void *pthread_t_ptr,
//                              void *pthread_set_self, void *dlopen,
//                              void *pause);
// x0=path, x1=pthread_t_ptr, x2=_pthread_set_self, x3=dlopen, x4=pause

    .text
    .align 4
    .global _oll_pthread_bootstrap
    .private_extern _oll_pthread_bootstrap

_oll_pthread_bootstrap:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp

    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    mov     x19, x0                 // path
    mov     x20, x1                 // pthread_t_ptr
    mov     x21, x3                 // dlopen
    mov     x22, x4                 // pause

    mov     x0, x20
    blr     x2                      // _pthread_set_self(pthread_t_ptr)

    mov     x0, x19
    mov     w1, #2                  // RTLD_NOW
    blr     x21                     // dlopen(path, RTLD_NOW)

    blr     x22                     // pause()

    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret