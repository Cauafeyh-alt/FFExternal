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
//  -10   thread_create_running failed
//  -11   mach_vm_allocate(stub_remote) failed
//  -12   mach_vm_write(stub_remote) failed
//  -13   mach_vm_protect(stub_remote) failed
//  -14   timeout waiting for dlopen (15 s) — aux thread still alive
//  -15   pthread_create failed inside the target
//  -16   dlopen returned NULL (bad arch / missing deps / signature)
//
// Two-thread model:
//   - "bootstrap" thread: spawns the pthread via pthread_create, then
//     parks in a usleep(100ms) loop. Killed via thread_terminate().
//   - "aux" pthread: runs dlopen, writes flag 1/2/3 to result_slot+264,
//     then polls result_slot+260 (shutdown) at 50 ms intervals. On
//     shutdown=1, writes finished=4 to result_slot+268 and calls
//     pthread_exit().
//
// Cleanup: on all return paths the injector
//   1. writes shutdown=1 to result_slot+260,
//   2. polls result_slot+268 for finished=4 (2 s max),
//   3. thread_terminate()s the bootstrap thread,
//   4. frees every remote allocation.
// If finished=4 is NOT observed (rare - aux thread wedged in dlopen or
// scheduler starved), conservative cleanup: only stack_addr and
// pthread_t_slot are freed; path/stub/args/result are leaked (~600 B).
// A leak beats a use-after-free in a live thread.

#ifdef __cplusplus
extern "C" {
#endif

int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif // OLL_INJECTOR_HPP