// injector_stub.S — bootstrap de thread crua para dlopen remoto
// Assinatura C:
//   void oll_pthread_bootstrap(void *path,
//                              void *pthread_t_ptr,
//                              void *pthread_set_self_fn,
//                              void *dlopen_fn,
//                              void *pause_fn);
// x0=path, x1=pthread_t_ptr, x2=_pthread_set_self, x3=dlopen, x4=pause
//
// Sequência:
//   1) mov args para registradores callee-saved (x19..x22)
//   2) x0 = pthread_t_ptr ; blr x2  (_pthread_set_self)
//   3) x0 = path ; w1 = 2 (RTLD_NOW) ; blr x3  (dlopen)
//   4) blr x4  (pause — nunca retorna)
//
// Nota: _pthread_set_self consome o _pthread struct zeroed
// (alocado pelo injetor). Depois disso a thread é pthread válida.

    .text
    .align 4
    .global _oll_pthread_bootstrap
    .private_extern _oll_pthread_bootstrap

_oll_pthread_bootstrap:
    // prólogo: salva LR e frame
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp

    // callee-saved
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    mov     x19, x0                 // path
    mov     x20, x1                 // pthread_t_ptr
    mov     x21, x3                 // dlopen
    mov     x22, x4                 // pause

    // --- _pthread_set_self(pthread_t_ptr) ---
    mov     x0, x20
    blr     x2

    // --- dlopen(path, RTLD_NOW) ---
    mov     x0, x19
    mov     w1, #2
    blr     x21

    // --- pause() — nunca retorna ---
    blr     x22

    // se pause retornar (não deve), cai no epílogo
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ldp     x29, x30, [sp], #16
    ret