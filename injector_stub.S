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
    cbnz    w0, set_fail

    b       park

set_fail:
    mov     w0, #2
    str     w0, [x20, #264]  // result_slot+264 = 2

park:
    movz    w0, #0x86A0      // 100_000 us
    movk    w0, #0x1, lsl #16
    blr     x21              // usleep(100000)
    b       park

// x0 = args_struct { path, dlopen, pthread_exit, result_slot, usleep,
//                    mach_thread_self_fn, thread_info_fn, self_thread_id_slot }
// x19=path x20=dlopen x21=pthread_exit x22=result_slot x23=usleep
// x24=mach_thread_self x25=thread_info x26=args_struct x27=self_thread_id_slot
_oll_thread_func:
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!
    stp     x23, x24, [sp, #-16]!
    stp     x25, x26, [sp, #-16]!
    stp     x27, x28, [sp, #-16]!
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp

    mov     x26, x0              // args_struct

    ldp     x19, x20, [x26]      // path, dlopen
    ldp     x21, x22, [x26, #16] // pthread_exit, result_slot
    ldr     x23, [x26, #32]      // usleep_fn
    ldr     x24, [x26, #40]      // mach_thread_self_fn
    ldr     x25, [x26, #48]      // thread_info_fn
    ldr     x27, [x26, #56]      // self_thread_id_slot

    // Record own kernel-unique thread_id BEFORE dlopen.
    // mach_thread_self() returns the port for the calling thread.
    blr     x24
    mov     w8, w0               // port name (target namespace)

    // thread_info(port, THREAD_IDENTIFIER_INFO, buf, &cnt)
    // THREAD_IDENTIFIER_INFO = 4  (XNU osfmk/mach/thread_info.h)
    // struct thread_identifier_info = { u64 thread_id; u64 thread_handle; u64 dispatch_qaddr; }
    // sizeof = 24; THREAD_IDENTIFIER_INFO_COUNT = 24/4 = 6
    sub     sp, sp, #32
    mov     w0, w8
    mov     w1, #4               // THREAD_IDENTIFIER_INFO  <-- CORRIGIDO (era 18)
    mov     x2, sp               // buf
    add     x3, sp, #24          // &count
    mov     w4, #6               // THREAD_IDENTIFIER_INFO_COUNT
    str     w4, [x3]
    blr     x25
    cbnz    w0, skip_tid_write   // <-- CORRIGIDO: se thread_info falhou, NÃO escreve
    ldr     x8, [sp]             // buf[0..7] = thread_id
    str     x8, [x27]            // self_thread_id_slot = thread_id
skip_tid_write:
    add     sp, sp, #32

    // dlopen(path, RTLD_NOW=2)
    mov     x0, x19
    mov     w1, #2
    blr     x20

    cbz     x0, dlopen_fail

    mov     w1, #1
    str     w1, [x22, #264]      // result = 1 (ok)
    b       wait_shutdown

dlopen_fail:
    mov     w1, #3
    str     w1, [x22, #264]      // result = 3 (dlopen NULL)

// Poll +260 (shutdown) até virar 1. usleep 50 ms via libc (blr x23).
wait_shutdown:
    mov     w9, #4
    str     w9, [x22, #268]      // intent = 4

poll_loop:
    ldr     w10, [x22, #260]
    cbnz    w10, do_exit
    mov     x0, #50000           // 50 ms
    blr     x23                  // usleep(50000)
    b       poll_loop

do_exit:
    mov     w4, #7
    str     w4, [x22, #272]      // dying = 7
    dmb     ish

    mov     x0, #0
    blr     x21                  // pthread_exit(NULL) — não retorna

    // Restore only reached if pthread_exit somehow returns (shouldn't).
    ldp     x29, x30, [sp], #16
    ldp     x27, x28, [sp], #16
    ldp     x25, x26, [sp], #16
    ldp     x23, x24, [sp], #16
    ldp     x21, x22, [sp], #16
    ldp     x19, x20, [sp], #16
    ret

_oll_pthread_bootstrap_end:
    .data
    .align 3
_oll_pthread_bootstrap_size:
    .quad (_oll_pthread_bootstrap_end - _oll_pthread_bootstrap)