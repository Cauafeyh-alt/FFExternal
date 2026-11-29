// File: tweak/mach_vm_shim.h
#pragma once
#include <mach/mach.h>
#include <mach/mach_types.h>
#include <mach/vm_types.h>
#include <mach/vm_region.h>
#include <mach/vm_prot.h>

#ifdef __cplusplus
extern "C" {
#endif

kern_return_t mach_vm_read_overwrite(vm_map_read_t     target_task,
                                     mach_vm_address_t address,
                                     mach_vm_size_t    size,
                                     mach_vm_address_t data,
                                     mach_vm_size_t   *outsize);

kern_return_t mach_vm_write(vm_map_t          target_task,
                            mach_vm_address_t address,
                            vm_offset_t       data,
                            mach_msg_type_number_t dataCnt);

kern_return_t mach_vm_region(vm_map_read_t     target_task,
                             mach_vm_address_t *address,
                             mach_vm_size_t    *size,
                             vm_region_flavor_t flavor,
                             vm_region_info_t   info,
                             mach_msg_type_number_t *infoCnt,
                             mach_port_t       *object_name);

#ifdef __cplusplus
}
#endif