#ifndef OLL_INJECTOR_HPP
#define OLL_INJECTOR_HPP

// oll_inject — remote dlopen injection for iOS (ARM64).
//
// Returns:
//    0   success — dylib loaded
//   -1   bad arguments: null/empty path, non-absolute, not in allowlist,
//        pid not found, or target == self
//   -2   task_for_pid failed (missing entitlement or dead proc)
//   -3   failed to resolve dlopen/pthread_create/pthread_exit/usleep/
//        mach_thread_self/thread_info
//   -4   mach_vm_allocate(path_addr) failed
//   -5   mach_vm_write(path_addr) failed
//   -6   mach_vm_allocate(result_slot/self_thread_id_slot/args_struct) failed
//   -7   mach_vm_write(args_struct) failed
//   -8   mach_vm_allocate(stack_addr) failed
//   -9   mach_vm_protect(stack_addr) failed
//  -10   thread_create_running failed (PAC / W^X / bad state)
//  -11   mach_vm_allocate(stub_remote) failed
//  -12   mach_vm_write(stub_remote) failed
//  -13   mach_vm_protect(stub_remote) failed
//  -14   timeout waiting for dlopen (15 s)
//  -15   pthread_create failed inside the target
//  -16   dlopen returned NULL (bad arch / missing deps / signature)
//
// Thread lifecycle:
//   - "bootstrap" thread: spawns the aux pthread via pthread_create,
//     then parks in a usleep(100ms) loop. Killed via thread_terminate().
//     thread_terminate is reliable because the bootstrap is in a syscall
//     loop (interruptible).
//   - "aux" pthread: runs mach_thread_self() → thread_info(...) to record
//     its own kernel-unique thread_id, then dlopen(), writes result flag
//     1/2/3 to result_slot+264, then polls result_slot+260 (shutdown) at
//     50 ms. On shutdown=1, writes intent=4 (result_slot+268) and dying=7
//     (result_slot+272), then calls pthread_exit().
//     NOTE: intent and dying are *intent signals*, not proof of death.
//     pthread_exit does not return, so no in-memory flag can prove the
//     thread is gone.
//
// thread_id acquisition (v9.1 fix):
//   The stub calls thread_info(mach_thread_self(), THREAD_IDENTIFIER_INFO=4,
//   &buf, &count) BEFORE dlopen. struct thread_identifier_info is 24 bytes
//   (u64 thread_id, u64 thread_handle, u64 dispatch_qaddr), count = 6.
//   The stub ONLY writes buf->thread_id to self_thread_id_slot if
//   thread_info returns KERN_SUCCESS (w0 == 0). On failure the slot
//   remains zero and ConfirmAuxDead() cannot confirm — the caller LEAKs
//   conservatively.
//
// Cleanup contract (v3.1 — kernel-unique thread_id confirmation):
//   1. thread_terminate() the bootstrap thread unconditionally.
//   2. Write shutdown=1 to result_slot+260.
//   3. ConfirmAuxDead() — reads the 8-byte thread_id the aux wrote to
//      self_thread_id_slot BEFORE dlopen. Iterates task_threads() on the
//      target, calls thread_info(THREAD_IDENTIFIER_INFO=4) on each thread,
//      and compares thread_id fields. thread_id is a kernel-unique
//      64-bit identifier that does NOT change across port namespaces,
//      so this comparison is correct.
//      If no thread in the target carries the aux's thread_id across
//      >=2 consecutive polls AND total thread count <= baseline, the
//      aux thread is dead — confirmed by the kernel.
//   4. Free path_addr, args_struct_addr, stack_addr, and the bootstrap
//      thread port unconditionally.
//   5. Free stub_remote, result_slot, and self_thread_id_slot ONLY if
//      step 3 confirmed death.
//   6. If step 3 did not confirm, LEAK those three regions (~700 B).
//      A leak beats use-after-free in a live thread.
//
// result_slot layout (384 B allocated):
//   +260  shutdown        (injector → aux)
//   +264  result          (aux → injector: 1=ok 2=pc failed 3=dlopen null)
//   +268  intent          (aux → injector: 4 = about to pthread_exit)
//   +272  dying           (aux → injector: 7 = written just before exit)
//   +276..+383            unused
//
// self_thread_id_slot (8 B) holds the aux's own thread_id, written by
// the aux via thread_info(mach_thread_self(), THREAD_IDENTIFIER_INFO=4)
// before dlopen, ONLY on KERN_SUCCESS. This is the ONLY field the
// injector trusts to confirm death.

#ifdef __cplusplus
extern "C" {
#endif

int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif // OLL_INJECTOR_HPP