#ifndef OLL_INJECTOR_HPP
#define OLL_INJECTOR_HPP

// oll_inject — remote dlopen injection for iOS (ARM64).
//
// Returns:
//    0   success — dylib loaded
//   -1   bad arguments: null/empty path, non-absolute, not in allowlist,
//        pid not found, or target == self
//   -2   task_for_pid failed (missing entitlement or dead proc)
//   -3   failed to resolve dlopen/pthread_create/pthread_exit/usleep
//   -4   mach_vm_allocate(path_addr) failed
//   -5   mach_vm_write(path_addr) failed
//   -6   mach_vm_allocate(result_slot/pthread_t_slot/args_struct) failed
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
//   - "aux" pthread: runs dlopen, writes result flag 1/2/3 to
//     result_slot+264, then polls result_slot+260 (shutdown) at 50 ms.
//     On shutdown=1, writes intent=4 (result_slot+268) and dying=7
//     (result_slot+272), then calls pthread_exit().
//     NOTE: intent and dying are *intent signals*, not proof of death.
//     pthread_exit does not return, so no in-memory flag can prove the
//     thread is gone.
//
// Cleanup contract (FIXED in audit 10):
//   1. thread_terminate() the bootstrap thread unconditionally.
//   2. Write shutdown=1 to result_slot+260.
//   3. Poll the kernel via thread_info() on the pthread_t read from
//      pthread_t_slot (which is a mach port) to CONFIRM the aux thread
//      is gone. This is real proof, not a memory flag.
//   4. Free path_addr, args_struct_addr, stack_addr, and the bootstrap
//      thread port unconditionally (aux never touches them post-spawn).
//   5. Free stub_remote, result_slot, and pthread_t_slot ONLY if step 3
//      confirmed death.
//   6. If step 3 did not confirm (rare — aux wedged in dlopen, or
//      scheduler starved, or thread_info returns transient error),
//      LEAK those three regions (~700 B). A leak beats use-after-free
//      in a live thread, which would crash the target process.
//
// result_slot layout (384 B allocated):
//   +260  shutdown   (injector → aux)
//   +264  result     (aux → injector: 1=ok 2=pc failed 3=dlopen null)
//   +268  intent     (aux → injector: 4 = about to pthread_exit)
//   +272  dying      (aux → injector: 7 = written just before exit)
//   +276..+383       unused
//
// pthread_t_slot (8 B) contains the mach port name of the aux thread
// inside the target task. The injector reads it and calls thread_info()
// on it to verify liveness — this is the only reliable liveness signal.

#ifdef __cplusplus
extern "C" {
#endif

int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif // OLL_INJECTOR_HPP