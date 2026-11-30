#ifndef MACH_VM_SHIM_H
#define MACH_VM_SHIM_H
#include <mach/mach.h>
#include <mach/vm_map.h>
#ifdef __cplusplus
extern "C" {
#endif
kern_return_t mach_vm_allocate(vm_map_t target, mach_vm_address_t *address, mach_vm_size_t size, int flags);
kern_return_t mach_vm_write(vm_map_t target_task, mach_vm_address_t address, vm_offset_t data, mach_msg_type_number_t dataCnt);
kern_return_t mach_vm_protect(vm_map_t target_task, mach_vm_address_t address, mach_vm_size_t size, boolean_t set_maximum, vm_prot_t new_protection);
#ifdef __cplusplus
}
#endif
#endif