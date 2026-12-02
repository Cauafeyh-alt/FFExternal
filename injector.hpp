#ifndef OLL_INJECTOR_HPP
#define OLL_INJECTOR_HPP

// oll_inject — remote dlopen injection for iOS (ARM64).
//
// Returns:
//    0   success — dylib loaded (verified via dlopen return value)
//   -1   bad arguments: null/empty path, non-absolute path, path not in
//        allowlist, target pid not found, or target == self
//   -2   task_for_pid failed (missing entitlement, wrong pid, or dead proc)
//   -3   failed to resolve one of: dlopen / pthread_create / pthread_exit / pause
//   -4   mach_vm_allocate(path_addr) failed
//   -5   mach_vm_write(path_addr) failed
//   -6   mach_vm_allocate(result_slot / pthread_t_slot / args_struct_addr) failed
//   -7   mach_vm_write(args_struct_addr) failed
//   -8   mach_vm_allocate(stack_addr) failed
//   -9   mach_vm_protect(stack_addr) failed
//  -10   thread_create_running failed
//  -11   mach_vm_allocate(stub_remote) failed
//  -12   mach_vm_write(stub_remote) failed
//  -13   mach_vm_protect(stub_remote) failed
//  -14   timeout waiting for the bootstrap thread (15 s)
//  -15   pthread_create failed inside the target
//  -16   dlopen returned NULL inside the target (path exists but dylib
//        refused to load — bad arch, missing deps, code signature)
//
// Cleanup: on EVERY return path (including timeout -14), the bootstrap
// thread is forcibly terminated via thread_terminate(), waited on until
// dead, and every remote allocation is deallocated. The `pause()` loop in
// the assembly stub means the thread never exits on its own — the injector
// is responsible for killing it.

#ifdef __cplusplus
extern "C" {
#endif

int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif // OLL_INJECTOR_HPP