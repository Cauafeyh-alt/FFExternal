#ifndef INJECTOR_HPP
#define INJECTOR_HPP

#ifdef __cplusplus
extern "C" {
#endif

// Injeta `dylib_path` no processo `target_proc` via Mach thread + dlopen remoto.
// Retornos:
//    0   dylib carregada e thread remota encerrada
//   -1   parâmetro inválido, path != kCanonicalDylibPath, ou processo não achado
//   -2   task_for_pid negou (entitlement ou processo hardened)
//   -3   endereço de dlopen zero
//   -4   mach_vm_allocate (path) falhou
//   -5   mach_vm_write (path) falhou
//   -6   mach_vm_allocate (slot) falhou
//   -7   mach_vm_write (slot) falhou
//   -8   mach_vm_allocate (shellcode) falhou
//   -9   mach_vm_write (shellcode) falhou
//  -10   mach_vm_protect RX (shellcode) falhou
//  -11   mach_vm_allocate (stack) falhou
//  -12   mach_vm_protect RW (stack) falhou
//  -13   thread_create_running falhou
//  -14   slot não mudou em 10s (thread não escreveu)
//  -15   dlopen executou e retornou NULL (path/codesig/arch)
//  -16   dylib carregou, thread não morreu confirmada
int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif