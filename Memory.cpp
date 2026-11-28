#include "hack.hpp"

#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach-o/loader.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cinttypes>
#include <cstddef>
#include <chrono>
#include <cstdio>
#include <cstdarg>
#include <cstring>
#include <fstream>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

// -----------------------------------------------------------------------------
// Logging
// -----------------------------------------------------------------------------

char g_LogPath[512] = "";
static std::mutex g_LogMutex;

extern "C" void set_log_path(const char* path) {
    std::lock_guard<std::mutex> lock(g_LogMutex);
    if (!path) {
        g_LogPath[0] = '\0';
        return;
    }
    std::strncpy(g_LogPath, path, sizeof(g_LogPath) - 1);
    g_LogPath[sizeof(g_LogPath) - 1] = '\0';
}

void Log(const std::string& msg) {
    std::lock_guard<std::mutex> lock(g_LogMutex);
    if (g_LogPath[0] == '\0') return;

    FILE* file = std::fopen(g_LogPath, "a");
    if (!file) return;
    std::fprintf(file, "%s\n", msg.c_str());
    std::fclose(file);
}

static void Logf(const char* format, ...) {
    char buffer[768];
    va_list args;
    va_start(args, format);
    std::vsnprintf(buffer, sizeof(buffer), format, args);
    va_end(args);
    Log(buffer);
}

static_assert(sizeof(vm_size_t) == sizeof(uintptr_t),
              "ARM64 only: vm_size_t must match uintptr_t");
static_assert(sizeof(vm_address_t) == sizeof(uintptr_t),
              "ARM64 only: vm_address_t must match uintptr_t");

// -----------------------------------------------------------------------------
// Safe Mach VM conversions and reads
// -----------------------------------------------------------------------------

static bool ToVmAddress(uintptr_t value, vm_address_t& out) {
    out = static_cast<vm_address_t>(value);
    return static_cast<uintptr_t>(out) == value;
}

static bool ToVmSize(uintptr_t value, vm_size_t& out) {
    out = static_cast<vm_size_t>(value);
    return static_cast<uintptr_t>(out) == value;
}

static bool RangeInBounds(uintptr_t address,
                          uintptr_t length,
                          uintptr_t base,
                          uintptr_t total) {
    uintptr_t addressEnd = 0;
    uintptr_t baseEnd = 0;
    if (length == 0 || total == 0) return false;
    if (!SafeAdd(address, length, addressEnd)) return false;
    if (!SafeAdd(base, total, baseEnd)) return false;
    return address >= base && addressEnd <= baseEnd;
}

static bool ReadRemote(mach_port_t task,
                       uintptr_t address,
                       void* output,
                       size_t length) {
    if (task == MACH_PORT_NULL || address == 0 || !output || length == 0) {
        return false;
    }

    vm_address_t vmAddress = 0;
    vm_size_t vmLength = 0;
    if (!ToVmAddress(address, vmAddress) ||
        !ToVmSize(static_cast<uintptr_t>(length), vmLength)) {
        return false;
    }

    vm_size_t received = vmLength;
    const kern_return_t result = vm_read_overwrite(
        task,
        vmAddress,
        vmLength,
        reinterpret_cast<vm_address_t>(output),
        &received);

    return result == KERN_SUCCESS && received == vmLength;
}

template <typename T>
static bool ReadRemoteValue(mach_port_t task, uintptr_t address, T& output) {
    output = T{};
    return ReadRemote(task, address, &output, sizeof(T));
}


// -----------------------------------------------------------------------------
// VM region enumeration
// vm_region_64 returns the region containing or following the requested cursor.
// On failure we stop enumeration; stepping through holes 1 MB at a time was a
// source of huge delays and could skip mappings unpredictably.
// -----------------------------------------------------------------------------

struct RegionInfo {
    uintptr_t base = 0;
    uintptr_t size = 0;
    vm_prot_t protection = 0;
};

static bool WalkRegion(mach_port_t task,
                       uintptr_t cursor,
                       RegionInfo& output) {
    if (task == MACH_PORT_NULL) return false;

    vm_address_t address = 0;
    if (!ToVmAddress(cursor, address)) return false;

    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;

    const kern_return_t result = vm_region_64(
        task,
        &address,
        &size,
        VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info),
        &infoCount,
        &objectName);

    if (objectName != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), objectName);
    }

    if (result != KERN_SUCCESS || size == 0) return false;

    output.base = static_cast<uintptr_t>(address);
    output.size = static_cast<uintptr_t>(size);
    output.protection = info.protection;
    return output.size != 0;
}

void CollectRegions(mach_port_t task,
                    std::vector<std::pair<uintptr_t, uintptr_t>>& regions) {
    regions.clear();
    if (task == MACH_PORT_NULL) return;

    uintptr_t cursor = 0;
    // The guard protects against a broken kernel response that does not advance.
    for (size_t guard = 0; guard < 1000000; ++guard) {
        RegionInfo region{};
        if (!WalkRegion(task, cursor, region)) break;

        uintptr_t next = 0;
        if (!SafeAdd(region.base, region.size, next) || next <= cursor) break;

        if ((region.protection & VM_PROT_READ) != 0) {
            regions.emplace_back(region.base, region.size);
        }
        cursor = next;
    }
}

struct ReadableRange {
    uintptr_t base = 0;
    uintptr_t size = 0;
    vm_prot_t protection = 0;
};

using ReadableSnapshot = std::shared_ptr<const std::vector<ReadableRange>>;

// Each invocation is a short resumable slice. The cursor is retained in memory
// for the current task/session, so the next invocation continues rather than
// monopolizing the game process for several minutes. One in-flight Mach call
// cannot be preempted, so this is a cooperative upper bound.
struct ScanBudget {
    using Clock = std::chrono::steady_clock;
    static constexpr auto kSlice = std::chrono::seconds(45);
    Clock::time_point started = Clock::now();
    Clock::time_point deadline = started + kSlice;

    bool CanContinue() const {
        return g_Running.load(std::memory_order_acquire) &&
               Clock::now() < deadline;
    }

    uint64_t ElapsedMs() const {
        return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(
            Clock::now() - started).count());
    }

    bool TimedOut() const { return Clock::now() >= deadline; }
};

static ReadableSnapshot SnapshotReadableRanges(mach_port_t task,
                                                const ScanBudget* budget = nullptr) {
    if (task == MACH_PORT_NULL) return {};

    auto result = std::make_shared<std::vector<ReadableRange>>();
    uintptr_t cursor = 0;
    for (size_t guard = 0; guard < 1000000; ++guard) {
        if (budget && !budget->CanContinue()) return {};

        RegionInfo region{};
        if (!WalkRegion(task, cursor, region)) break;

        uintptr_t next = 0;
        if (!SafeAdd(region.base, region.size, next) || next <= cursor) break;
        if ((region.protection & VM_PROT_READ) != 0) {
            result->push_back({region.base, region.size, region.protection});
        }
        cursor = next;
    }
    return result;
}

static void SplitReadableRanges(const ReadableSnapshot& snapshot,
                                std::vector<ReadableRange>& writable,
                                std::vector<ReadableRange>& nonWritable) {
    writable.clear();
    nonWritable.clear();
    if (!snapshot) return;
    writable.reserve(snapshot->size());
    nonWritable.reserve(snapshot->size());
    for (const auto& range : *snapshot) {
        if ((range.protection & VM_PROT_WRITE) != 0) {
            writable.push_back(range);
        } else {
            nonWritable.push_back(range);
        }
    }
}

// Diagnostic only: show where each exact string hit lives. The delta from
// UnityBase is NOT called an RVA because a hit may belong to global-metadata
// or another mapping rather than the UnityFramework image.
static void LogStringHitDetails(const char* stage,
                                const char* needleName,
                                const std::vector<uintptr_t>& hits,
                                const std::vector<ReadableRange>& searchedRanges,
                                uintptr_t unityBase) {
    if (!stage || !needleName) return;
    for (size_t index = 0; index < hits.size(); ++index) {
        const uintptr_t hit = hits[index];
        const ReadableRange* owner = nullptr;
        for (const auto& range : searchedRanges) {
            uintptr_t rangeEnd = 0;
            if (!SafeAdd(range.base, range.size, rangeEnd)) continue;
            if (hit >= range.base && hit < rangeEnd) {
                owner = &range;
                break;
            }
        }

        char delta[40] = "unknown";
        if (unityBase != 0) {
            if (hit >= unityBase) {
                std::snprintf(delta, sizeof(delta), "+0x%" PRIxPTR, hit - unityBase);
            } else {
                std::snprintf(delta, sizeof(delta), "-0x%" PRIxPTR, unityBase - hit);
            }
        }

        if (owner) {
            char protection[4] = {
                (owner->protection & VM_PROT_READ) ? 'r' : '-',
                (owner->protection & VM_PROT_WRITE) ? 'w' : '-',
                (owner->protection & VM_PROT_EXECUTE) ? 'x' : '-',
                '\0'
            };
            Logf("[SCAN] %s %s hit[%zu] addr=0x%" PRIxPTR
                 " delta_unitybase=%s range=0x%" PRIxPTR
                 " size=0x%" PRIxPTR " prot=%s",
                 stage, needleName, index, hit, delta,
                 owner->base, owner->size, protection);
        } else {
            Logf("[SCAN] %s %s hit[%zu] addr=0x%" PRIxPTR
                 " delta_unitybase=%s range=unknown",
                 stage, needleName, index, hit, delta);
        }
    }
}

// Sort readable mappings by proximity to UnityBase. Size is only a tie-breaker;
// a large mapping is never discarded or pushed behind merely for being large.
// This is important on the observed device: the string-bearing mapping was ~54 MiB.
static void PrioritizeRangesByUnityDistance(
    const std::vector<ReadableRange>& input,
    uintptr_t unityBase,
    std::vector<ReadableRange>& priority,
    std::vector<ReadableRange>& remainder) {
    constexpr uintptr_t kNearDistance = 512ULL * 1024ULL * 1024ULL;
    priority.clear();
    remainder.clear();
    priority.reserve(input.size());
    remainder.reserve(input.size());

    for (const auto& range : input) {
        const uintptr_t distance = (unityBase == 0)
            ? UINTPTR_MAX
            : (range.base >= unityBase ? range.base - unityBase : unityBase - range.base);
        if (unityBase == 0 || distance <= kNearDistance) priority.push_back(range);
        else remainder.push_back(range);
    }

    auto byDistanceThenSize = [unityBase](const ReadableRange& a,
                                          const ReadableRange& b) {
        const uintptr_t da = unityBase == 0 ? UINTPTR_MAX
            : (a.base >= unityBase ? a.base - unityBase : unityBase - a.base);
        const uintptr_t db = unityBase == 0 ? UINTPTR_MAX
            : (b.base >= unityBase ? b.base - unityBase : unityBase - b.base);
        if (da != db) return da < db;
        return a.size < b.size;
    };
    std::stable_sort(priority.begin(), priority.end(), byDistanceThenSize);
    std::stable_sort(remainder.begin(), remainder.end(), byDistanceThenSize);
}

// A short-lived, task-scoped map snapshot. The map is only a read-safety hint;
// every actual access is still checked with vm_read_overwrite. A task-port
// change or a failed session validation invalidates this cache.
static std::mutex g_RangesCacheMutex;
static mach_port_t g_RangesCacheTask = MACH_PORT_NULL;
static ReadableSnapshot g_RangesCache;
static std::chrono::steady_clock::time_point g_RangesCacheUpdated{};
static constexpr std::chrono::seconds kRangesCacheTTL{3};

void InvalidateReadableRangesCache() {
    std::lock_guard<std::mutex> lock(g_RangesCacheMutex);
    g_RangesCache.reset();
    g_RangesCacheTask = MACH_PORT_NULL;
    g_RangesCacheUpdated = std::chrono::steady_clock::time_point{};
}

static ReadableSnapshot GetCachedReadableRanges(mach_port_t task,
                                                  bool forceRefresh = false,
                                                  const ScanBudget* budget = nullptr) {
    if (task == MACH_PORT_NULL) return {};

    std::lock_guard<std::mutex> lock(g_RangesCacheMutex);
    const auto now = std::chrono::steady_clock::now();
    const bool sameTask = (g_RangesCacheTask == task);
    const bool fresh = g_RangesCache && !g_RangesCache->empty() && sameTask &&
        g_RangesCacheUpdated.time_since_epoch().count() != 0 &&
        (now - g_RangesCacheUpdated) < kRangesCacheTTL;

    if (!forceRefresh && fresh) return g_RangesCache;

    ReadableSnapshot refreshed = SnapshotReadableRanges(task, budget);
    if (!refreshed || refreshed->empty()) {
        g_RangesCache.reset();
        g_RangesCacheTask = MACH_PORT_NULL;
        g_RangesCacheUpdated = std::chrono::steady_clock::time_point{};
        return {};
    }

    g_RangesCacheTask = task;
    g_RangesCache = std::move(refreshed);
    // Start the TTL after the region walk has completed, not before it.
    g_RangesCacheUpdated = std::chrono::steady_clock::now();
    return g_RangesCache;
}

static bool IsReadableIn(const std::vector<ReadableRange>& ranges,
                         uintptr_t address,
                         size_t length = 1) {
    if (address == 0 || length == 0 || ranges.empty()) return false;

    auto it = std::upper_bound(
        ranges.begin(), ranges.end(), address,
        [](uintptr_t value, const ReadableRange& range) {
            return value < range.base;
        });

    if (it == ranges.begin()) return false;
    --it;
    return RangeInBounds(address, static_cast<uintptr_t>(length),
                         it->base, it->size);
}

static bool FastIsReadable(uintptr_t address,
                           const ReadableSnapshot& snapshot,
                           size_t length = 1) {
    return snapshot && IsReadableIn(*snapshot, address, length);
}

static bool FastIsWritable(uintptr_t address,
                           const ReadableSnapshot& snapshot,
                           size_t length = 1) {
    if (!snapshot || address == 0 || length == 0) return false;
    auto it = std::upper_bound(
        snapshot->begin(), snapshot->end(), address,
        [](uintptr_t value, const ReadableRange& range) {
            return value < range.base;
        });
    if (it == snapshot->begin()) return false;
    --it;
    return (it->protection & VM_PROT_WRITE) != 0 &&
           RangeInBounds(address, static_cast<uintptr_t>(length),
                         it->base, it->size);
}

static size_t BytesAvailableInRange(uintptr_t address,
                                    size_t requested,
                                    const ReadableSnapshot& snapshot) {
    if (!snapshot || requested == 0) return 0;

    auto it = std::upper_bound(
        snapshot->begin(), snapshot->end(), address,
        [](uintptr_t value, const ReadableRange& range) {
            return value < range.base;
        });
    if (it == snapshot->begin()) return 0;
    --it;

    uintptr_t end = 0;
    if (!SafeAdd(it->base, it->size, end) || address < it->base || address >= end) {
        return 0;
    }

    const uintptr_t available = end - address;
    return static_cast<size_t>(std::min<uintptr_t>(available, requested));
}

static bool ReadCString(mach_port_t task,
                        uintptr_t address,
                        char* output,
                        size_t capacity,
                        const ReadableSnapshot& snapshot) {
    if (task == MACH_PORT_NULL || address == 0 || !output || capacity < 2) {
        return false;
    }

    std::memset(output, 0, capacity);
    const size_t readable = BytesAvailableInRange(address, capacity, snapshot);
    if (readable == 0) return false;

    vm_address_t vmAddress = 0;
    vm_size_t vmLength = 0;
    if (!ToVmAddress(address, vmAddress) ||
        !ToVmSize(static_cast<uintptr_t>(readable), vmLength)) {
        return false;
    }

    vm_size_t received = vmLength;
    const kern_return_t result = vm_read_overwrite(
        task,
        vmAddress,
        vmLength,
        reinterpret_cast<vm_address_t>(output),
        &received);

    if (result != KERN_SUCCESS || received == 0 || received > vmLength) {
        return false;
    }

    // Accept only a NUL byte that was actually read from the target process.
    return std::memchr(output, '\0', static_cast<size_t>(received)) != nullptr;
}

bool IsAddressValid(uintptr_t address, vm_prot_t requiredProtection) {
    mach_port_t task = GetTaskPort();
    if (task == MACH_PORT_NULL || address == 0) return false;

    RegionInfo region{};
    if (!WalkRegion(task, address, region)) return false;
    return RangeInBounds(address, 1, region.base, region.size) &&
           ((region.protection & requiredProtection) == requiredProtection);
}

// -----------------------------------------------------------------------------
// Task lookup
// -----------------------------------------------------------------------------

mach_port_t get_task_port(const char* processName) {
    if (!processName || processName[0] == '\0') return MACH_PORT_NULL;

    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t bytes = 0;
    if (sysctl(mib, 4, nullptr, &bytes, nullptr, 0) < 0 || bytes == 0) {
        return MACH_PORT_NULL;
    }

    std::vector<struct kinfo_proc> processes(
        (bytes + sizeof(struct kinfo_proc) - 1) / sizeof(struct kinfo_proc));
    size_t returnedBytes = processes.size() * sizeof(struct kinfo_proc);
    if (sysctl(mib, 4, processes.data(), &returnedBytes, nullptr, 0) < 0 ||
        returnedBytes > processes.size() * sizeof(struct kinfo_proc)) {
        return MACH_PORT_NULL;
    }

    const size_t count = returnedBytes / sizeof(struct kinfo_proc);
    pid_t processId = -1;
    for (size_t index = 0; index < count; ++index) {
        if (std::strstr(processes[index].kp_proc.p_comm, processName) != nullptr) {
            processId = processes[index].kp_proc.p_pid;
            break;
        }
    }
    if (processId <= 0) return MACH_PORT_NULL;

    mach_port_t task = MACH_PORT_NULL;
    if (task_for_pid(mach_task_self(), processId, &task) != KERN_SUCCESS) {
        return MACH_PORT_NULL;
    }
    return task;
}

// -----------------------------------------------------------------------------
// UnityFramework Mach-O identification and build UUID
// -----------------------------------------------------------------------------

static std::mutex g_UnityUUIDMutex;
static std::array<uint8_t, 16> g_UnityUUID{};
static bool g_UnityUUIDValid = false;

static bool CopyUnityUUID(std::array<uint8_t, 16>& output) {
    std::lock_guard<std::mutex> lock(g_UnityUUIDMutex);
    if (!g_UnityUUIDValid) return false;
    output = g_UnityUUID;
    return true;
}

static const char* BoundedFind(const char* text,
                               size_t textLength,
                               const char* needle) {
    if (!text || !needle) return nullptr;
    const size_t needleLength = std::strlen(needle);
    if (needleLength == 0) return text;
    if (textLength < needleLength) return nullptr;

    for (size_t index = 0; index <= textLength - needleLength; ++index) {
        if (std::memcmp(text + index, needle, needleLength) == 0) {
            return text + index;
        }
    }
    return nullptr;
}

uintptr_t FindUnityBase() {
    mach_port_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return 0;

    std::vector<std::pair<uintptr_t, uintptr_t>> regions;
    CollectRegions(task, regions);

    for (const auto& region : regions) {
        if (region.second < sizeof(mach_header_64)) continue;

        mach_header_64 header{};
        if (!ReadRemote(task, region.first, &header, sizeof(header))) continue;
        if (header.magic != MH_MAGIC_64 || header.filetype != MH_DYLIB) continue;

        if (header.ncmds == 0 || header.ncmds > 4096 ||
            header.sizeofcmds < header.ncmds * sizeof(load_command) ||
            header.sizeofcmds > 0x100000) {
            continue;
        }

        std::vector<uint8_t> commands(header.sizeofcmds);
        uintptr_t commandsAddress = 0;
        if (!SafeAdd(region.first, sizeof(header), commandsAddress) ||
            !ReadRemote(task, commandsAddress, commands.data(), commands.size())) {
            continue;
        }

        bool isUnityFramework = false;
        bool hasUUID = false;
        uint64_t textVMSize = 0;
        std::array<uint8_t, 16> uuid{};
        size_t offset = 0;
        bool commandsValid = true;

        for (uint32_t index = 0; index < header.ncmds; ++index) {
            if (offset > commands.size() ||
                commands.size() - offset < sizeof(load_command)) {
                commandsValid = false;
                break;
            }

            load_command command{};
            std::memcpy(&command, commands.data() + offset, sizeof(command));
            if (command.cmdsize < sizeof(load_command) ||
                (command.cmdsize % 4) != 0 ||
                command.cmdsize > commands.size() - offset) {
                commandsValid = false;
                break;
            }

            const uint8_t* commandBytes = commands.data() + offset;
            if (command.cmd == LC_ID_DYLIB &&
                command.cmdsize >= sizeof(dylib_command)) {
                dylib_command dylib{};
                std::memcpy(&dylib, commandBytes, sizeof(dylib));
                if (dylib.dylib.name.offset < command.cmdsize) {
                    const size_t nameLength =
                        command.cmdsize - dylib.dylib.name.offset;
                    const char* name = reinterpret_cast<const char*>(
                        commandBytes + dylib.dylib.name.offset);
                    if (BoundedFind(name, nameLength, "UnityFramework")) {
                        isUnityFramework = true;
                    }
                }
            } else if (command.cmd == LC_UUID &&
                       command.cmdsize >= sizeof(uuid_command)) {
                uuid_command uuidCommand{};
                std::memcpy(&uuidCommand, commandBytes, sizeof(uuidCommand));
                std::memcpy(uuid.data(), uuidCommand.uuid, uuid.size());
                hasUUID = true;
            } else if (command.cmd == LC_SEGMENT_64 &&
                       command.cmdsize >= sizeof(segment_command_64)) {
                segment_command_64 segment{};
                std::memcpy(&segment, commandBytes, sizeof(segment));
                if (std::strncmp(segment.segname, "__TEXT", 16) == 0) {
                    textVMSize = segment.vmsize;
                }
            }

            offset += command.cmdsize;
        }

        if (!commandsValid || offset != commands.size() ||
            !isUnityFramework || !hasUUID || textVMSize == 0) {
            continue;
        }

        // The RVA anchor is the runtime address of the mapped __TEXT header,
        // not the ASLR slide alone. The header was read at region.first.
        const uintptr_t imageBase = region.first;

        RegionInfo baseRegion{};
        if (!WalkRegion(task, imageBase, baseRegion) ||
            !RangeInBounds(imageBase, 1, baseRegion.base, baseRegion.size) ||
            (baseRegion.protection & VM_PROT_EXECUTE) == 0) {
            continue;
        }

        {
            std::lock_guard<std::mutex> lock(g_UnityUUIDMutex);
            g_UnityUUID = uuid;
            g_UnityUUIDValid = true;
        }
        SetUnityBase(imageBase);
        Logf("[+] UnityFramework identificado: base=0x%" PRIxPTR, imageBase);
        return imageBase;
    }

    Log("[-] UnityFramework nao encontrado nas regioes legiveis.");
    return 0;
}

// -----------------------------------------------------------------------------
// String and Il2CppClass candidate discovery
// -----------------------------------------------------------------------------

struct Il2CppClassCheck {
    uintptr_t klass = 0;
    uintptr_t name_ptr = 0;
    uintptr_t name_off = 0;
    uintptr_t gc_off = 0;
    bool weak = false;
};

struct ClassLayoutPair {
    uintptr_t name_off;
    uintptr_t gc_off;
};

static constexpr ClassLayoutPair kKnownClassLayouts[] = {
    {0x10, 0x08},
    {0x18, 0x10},
};

static constexpr uintptr_t kStaticFieldsOffsets[] = {
    0xB8, 0xC0, 0xA8, 0xB0, 0x90, 0x98, 0xE0, 0xE8,
    0x88, 0x80, 0xD0, 0x70, 0x78, 0x100, 0x108, 0x110,
    0xC8, 0xD8, 0xF0, 0xF8
};

static bool IsKnownClassLayout(uintptr_t nameOffset, uintptr_t gcOffset) {
    for (const auto& layout : kKnownClassLayouts) {
        if (layout.name_off == nameOffset && layout.gc_off == gcOffset) {
            return true;
        }
    }
    return false;
}

static bool IsKnownStaticFieldsOffset(uintptr_t offset) {
    for (uintptr_t known : kStaticFieldsOffsets) {
        if (known == offset) return true;
    }
    return false;
}

static void AppendExactCStringHits(const char* buffer,
                                   size_t bytesAvailable,
                                   size_t startsOwned,
                                   uintptr_t chunkAddress,
                                   const std::string& needle,
                                   std::vector<uintptr_t>& output) {
    const size_t length = needle.size();
    if (length == 0 || bytesAvailable <= length) return;

    const char* cursor = buffer + length;
    const char* const end = buffer + bytesAvailable;
    while (cursor < end) {
        const char* nul = static_cast<const char*>(
            std::memchr(cursor, '\0', static_cast<size_t>(end - cursor)));
        if (!nul) break;

        const size_t nulIndex = static_cast<size_t>(nul - buffer);
        if (nulIndex >= length) {
            const size_t startIndex = nulIndex - length;
            if (startIndex < startsOwned &&
                std::memcmp(buffer + startIndex, needle.data(), length) == 0) {
                uintptr_t hit = 0;
                if (SafeAdd(chunkAddress, static_cast<uintptr_t>(startIndex), hit)) {
                    output.push_back(hit);
                }
            }
        }
        cursor = nul + 1;
    }
}

struct ReadSpan {
    size_t offset = 0;
    size_t length = 0;
};

struct ScanCursor {
    size_t regionIndex = 0;
    uintptr_t address = 0;
};

struct LocalReadView {
    const uint8_t* bytes = nullptr;
    uintptr_t base = 0;
    const std::vector<ReadSpan>* spans = nullptr;
};

// Reuse bytes already fetched for the current chunk before issuing another Mach
// read. This is particularly valuable for Il2CppClass fields in the same block.
static bool ReadLocalPointer(const LocalReadView& view,
                             uintptr_t address,
                             uintptr_t& output) {
    output = 0;
    if (!view.bytes || !view.spans || address < view.base) return false;
    const uintptr_t rawOffset = address - view.base;
    if (rawOffset > static_cast<uintptr_t>(SIZE_MAX)) return false;
    const size_t offset = static_cast<size_t>(rawOffset);
    for (const ReadSpan& span : *view.spans) {
        if (offset < span.offset || offset - span.offset > span.length) continue;
        const size_t within = offset - span.offset;
        if (within > span.length || sizeof(uintptr_t) > span.length - within) continue;
        std::memcpy(&output, view.bytes + offset, sizeof(output));
        return true;
    }
    return false;
}

// A normal read is one Mach call. On failure, probe a few distant 16-KiB
// slices first: if all fail, the task port/range is probably gone and we avoid
// a storm of tiny RPCs. If any probe succeeds, recursively salvage readable
// subranges down to minimumPiece, with a strict per-chunk RPC ceiling.
static bool ReadRemoteAdaptive(mach_port_t task,
                               uintptr_t address,
                               void* output,
                               size_t length,
                               size_t minimumPiece,
                               std::vector<ReadSpan>& readableSpans,
                               size_t& bytesRead,
                               const ScanBudget& budget) {
    readableSpans.clear();
    bytesRead = 0;
    if (length == 0 || !output || minimumPiece == 0) return false;

    auto* destination = static_cast<uint8_t*>(output);
    if (!budget.CanContinue()) return false;
    if (ReadRemote(task, address, destination, length)) {
        readableSpans.push_back({0, length});
        bytesRead = length;
        return true;
    }

    const size_t probeLength = std::min(minimumPiece, length);
    std::vector<uint8_t> probe(probeLength);
    bool remoteResponded = false;
    const size_t lastProbeOffset = length - probeLength;
    const size_t probeOffsets[] = {
        0,
        (lastProbeOffset / 2) & ~(sizeof(uintptr_t) - 1),
        lastProbeOffset & ~(sizeof(uintptr_t) - 1)
    };
    size_t previousProbeOffset = SIZE_MAX;
    for (size_t probeOffset : probeOffsets) {
        if (!budget.CanContinue()) return false;
        if (probeOffset == previousProbeOffset) continue;
        previousProbeOffset = probeOffset;
        uintptr_t probeAddress = 0;
        if (!SafeAdd(address, static_cast<uintptr_t>(probeOffset), probeAddress)) continue;
        if (ReadRemote(task, probeAddress, probe.data(), probeLength)) {
            remoteResponded = true;
            break;
        }
    }
    if (!remoteResponded) return false;

    std::vector<ReadSpan> successful;
    successful.reserve(32);
    std::vector<ReadSpan> pending;
    pending.reserve(128);
    pending.push_back({0, length});
    size_t pendingIndex = 0;
    size_t recoveryCalls = 0;
    constexpr size_t kMaxRecoveryReadsPerChunk = 96;

    // Breadth-first recovery tests both sides of a failed block before drilling
    // deeper into either side. This prevents a damaged low-address page from
    // consuming the entire recovery budget before readable higher pages are tried.
    while (pendingIndex < pending.size() &&
           recoveryCalls < kMaxRecoveryReadsPerChunk && budget.CanContinue()) {
        const ReadSpan failed = pending[pendingIndex++];
        if (failed.length <= minimumPiece) continue;

        size_t leftLength = failed.length / 2;
        leftLength &= ~(sizeof(uintptr_t) - 1);
        if (leftLength == 0 || leftLength >= failed.length) {
            leftLength = failed.length / 2;
        }
        const size_t rightLength = failed.length - leftLength;
        if (leftLength == 0 || rightLength == 0) continue;

        uintptr_t leftAddress = 0;
        uintptr_t rightAddress = 0;
        if (!SafeAdd(address, static_cast<uintptr_t>(failed.offset), leftAddress) ||
            !SafeAdd(leftAddress, static_cast<uintptr_t>(leftLength), rightAddress)) {
            continue;
        }

        if (!budget.CanContinue()) break;
        ++recoveryCalls;
        const bool leftOK = ReadRemote(task, leftAddress,
                                       destination + failed.offset, leftLength);
        if (leftOK) {
            successful.push_back({failed.offset, leftLength});
            bytesRead += leftLength;
        } else if (leftLength > minimumPiece) {
            pending.push_back({failed.offset, leftLength});
        }

        if (recoveryCalls >= kMaxRecoveryReadsPerChunk || !budget.CanContinue()) break;
        ++recoveryCalls;
        const bool rightOK = ReadRemote(task, rightAddress,
                                        destination + failed.offset + leftLength,
                                        rightLength);
        if (rightOK) {
            successful.push_back({failed.offset + leftLength, rightLength});
            bytesRead += rightLength;
        } else if (rightLength > minimumPiece) {
            pending.push_back({failed.offset + leftLength, rightLength});
        }
    }

    if (successful.empty()) return false;
    std::sort(successful.begin(), successful.end(),
              [](const ReadSpan& a, const ReadSpan& b) {
                  return a.offset < b.offset;
              });

    for (const ReadSpan& span : successful) {
        if (readableSpans.empty()) {
            readableSpans.push_back(span);
            continue;
        }
        ReadSpan& last = readableSpans.back();
        if (last.offset + last.length == span.offset) last.length += span.length;
        else readableSpans.push_back(span);
    }
    return true;
}

struct StringScanResult {
    size_t regionsVisited = 0;
    bool completed = false;
    bool foundStopCondition = false;
};

static void NormalizeStringHits(std::vector<std::vector<uintptr_t>>& hits) {
    for (auto& list : hits) {
        std::sort(list.begin(), list.end());
        list.erase(std::unique(list.begin(), list.end()), list.end());
    }
}

static StringScanResult ScanStringsMulti(
    mach_port_t task,
    const std::vector<ReadableRange>& regions,
    const std::vector<std::string>& needles,
    std::vector<std::vector<uintptr_t>>& output,
    const ScanBudget& budget,
    const char* stageLabel,
    const std::vector<std::vector<uintptr_t>>* seedHits = nullptr,
    int stopAfterNeedleIndex = -1) {
    StringScanResult result{};
    output.assign(needles.size(), {});
    if (seedHits && seedHits->size() == needles.size()) output = *seedHits;
    if (task == MACH_PORT_NULL || regions.empty() || needles.empty()) {
        result.completed = regions.empty();
        return result;
    }

    size_t maximumLength = 0;
    for (const auto& needle : needles) maximumLength = std::max(maximumLength, needle.size());
    if (maximumLength == 0) return result;

    constexpr uintptr_t kChunk = 4ULL * 1024ULL * 1024ULL;
    constexpr size_t kMinimumRead = 16ULL * 1024ULL;
    uintptr_t overlap = 0;
    uintptr_t readSize = 0;
    if (!SafeAdd(static_cast<uintptr_t>(maximumLength), 1, overlap) ||
        !SafeAdd(kChunk, overlap, readSize)) return result;

    std::vector<char> buffer(static_cast<size_t>(readSize));
    std::vector<ReadSpan> spans;
    uint64_t totalBytes = 0;
    uint64_t failedBytes = 0;
    size_t regionsVisited = 0;
    const auto progressStart = ScanBudget::Clock::now();

    auto stopConditionMet = [&]() {
        if (stopAfterNeedleIndex >= 0 &&
            static_cast<size_t>(stopAfterNeedleIndex) < output.size()) {
            return !output[static_cast<size_t>(stopAfterNeedleIndex)].empty();
        }
        for (const auto& list : output) if (list.empty()) return false;
        return !output.empty();
    };

    for (const ReadableRange& region : regions) {
        if (!budget.CanContinue()) break;
        ++regionsVisited;
        uintptr_t regionEnd = 0;
        if (!SafeAdd(region.base, region.size, regionEnd)) continue;

        uintptr_t address = region.base;
        while (address < regionEnd) {
            if (!budget.CanContinue()) break;
            const uintptr_t remaining = regionEnd - address;
            const uintptr_t requested = std::min(readSize, remaining);
            if (requested == 0 || requested > buffer.size()) break;

            size_t bytesRead = 0;
            const bool anyRead = ReadRemoteAdaptive(
                task, address, buffer.data(), static_cast<size_t>(requested),
                kMinimumRead, spans, bytesRead, budget);
            totalBytes += bytesRead;
            failedBytes += static_cast<uint64_t>(requested) - bytesRead;

            if (!budget.CanContinue()) break;
            if (anyRead) {
                const size_t startsInThisChunk = static_cast<size_t>(
                    std::min(kChunk, remaining));
                for (const ReadSpan& span : spans) {
                    const size_t spanEnd = span.offset + span.length;
                    if (span.offset >= startsInThisChunk) continue;
                    const size_t ownedEnd = std::min(spanEnd, startsInThisChunk);
                    if (ownedEnd <= span.offset) continue;
                    uintptr_t spanAddress = 0;
                    if (!SafeAdd(address, static_cast<uintptr_t>(span.offset), spanAddress)) continue;
                    const size_t startsOwned = ownedEnd - span.offset;
                    for (size_t needleIndex = 0; needleIndex < needles.size(); ++needleIndex) {
                        AppendExactCStringHits(
                            buffer.data() + span.offset, span.length, startsOwned,
                            spanAddress, needles[needleIndex], output[needleIndex]);
                    }
                }
            }

            const uintptr_t advance = std::min(kChunk, remaining);
            uintptr_t next = 0;
            if (!SafeAdd(address, advance, next) || next <= address) break;
            address = next;
        }

        NormalizeStringHits(output);
        if (!budget.CanContinue()) break;
        if (stopConditionMet()) {
            result.foundStopCondition = true;
            break; // Finish this whole region, then let candidate validation run.
        }

        if ((regionsVisited % 64) == 0) {
            const uint64_t elapsed = static_cast<uint64_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(
                    ScanBudget::Clock::now() - progressStart).count());
            Logf("[SCAN] %s progresso: regioes=%zu/%zu bytes=%" PRIu64
                 " hits_GF=%zu hits_MG=%zu elapsed_ms=%" PRIu64,
                 stageLabel, regionsVisited, regions.size(), totalBytes,
                 output.size() > 0 ? output[0].size() : 0,
                 output.size() > 1 ? output[1].size() : 0, elapsed);
        }
    }

    NormalizeStringHits(output);
    result.regionsVisited = regionsVisited;
    result.completed = budget.CanContinue() && regionsVisited == regions.size();
    Logf("[SCAN] %s: regioes=%zu/%zu bytes_ok=%" PRIu64
         " bytes_falha=%" PRIu64 " GameFacade=%zu MatchGame=%zu completo=%d early=%d elapsed_ms=%" PRIu64,
         stageLabel, regionsVisited, regions.size(), totalBytes, failedBytes,
         output.size() > 0 ? output[0].size() : 0,
         output.size() > 1 ? output[1].size() : 0,
         result.completed ? 1 : 0, result.foundStopCondition ? 1 : 0,
         budget.ElapsedMs());
    return result;
}

struct CandidateKey {
    uintptr_t klass = 0;
    uintptr_t name_off = 0;

    bool operator==(const CandidateKey& other) const {
        return klass == other.klass && name_off == other.name_off;
    }
};

struct CandidateKeyHash {
    size_t operator()(const CandidateKey& value) const {
        const size_t a = std::hash<uintptr_t>{}(value.klass);
        const size_t b = std::hash<uintptr_t>{}(value.name_off);
        return a ^ (b + static_cast<size_t>(0x9e3779b9U) + (a << 6) + (a >> 2));
    }
};

static bool IsCStringBoundaryBefore(mach_port_t task,
                                    uintptr_t address,
                                    const ReadableSnapshot& snapshot) {
    if (address == 0 || !snapshot) return false;
    // A string at the first byte of a mapped region is a valid start, even
    // when the previous mapping happens to be directly adjacent and readable.
    const auto first = std::lower_bound(
        snapshot->begin(), snapshot->end(), address,
        [](const ReadableRange& range, uintptr_t value) { return range.base < value; });
    if (first != snapshot->end() && first->base == address) return true;

    uintptr_t previousAddress = 0;
    if (!SafeSub(address, 1, previousAddress)) return true;
    if (!FastIsReadable(previousAddress, snapshot, 1)) return true;
    char previous = 0;
    return ReadRemote(task, previousAddress, &previous, sizeof(previous)) && previous == '\0';
}

static bool ValidateIl2CppClassAt(
    mach_port_t task,
    uintptr_t candidate,
    uintptr_t knownNamePointer,
    uintptr_t requiredNameOffset,
    uintptr_t requiredGCOffset,
    const std::unordered_set<uintptr_t>& stringAddresses,
    const ReadableSnapshot& snapshot,
    const LocalReadView& localView,
    Il2CppClassCheck& output,
    bool allowWeak,
    const ScanBudget& budget) {
    output = Il2CppClassCheck{};
    if (task == MACH_PORT_NULL || candidate == 0 || knownNamePointer == 0 ||
        !snapshot || !budget.CanContinue()) return false;
    if ((candidate % alignof(uintptr_t)) != 0) return false;
    if (!FastIsReadable(candidate, snapshot, 0x20)) return false;
    if (stringAddresses.find(knownNamePointer) == stringAddresses.end()) return false;

    uintptr_t imagePointer = 0;
    uintptr_t imageField = candidate;
    if ((!ReadLocalPointer(localView, imageField, imagePointer) &&
         !ReadRemoteValue(task, imageField, imagePointer)) ||
        imagePointer == 0 ||
        !FastIsReadable(imagePointer, snapshot, sizeof(uintptr_t))) {
        return false;
    }

    if (!budget.CanContinue()) return false;
    uintptr_t gcField = 0;
    uintptr_t gcPointer = 0;
    const bool gcRead =
        SafeAdd(candidate, requiredGCOffset, gcField) &&
        (ReadLocalPointer(localView, gcField, gcPointer) ||
         ReadRemoteValue(task, gcField, gcPointer));
    const bool gcValid = gcRead && gcPointer != 0 &&
                         FastIsReadable(gcPointer, snapshot, 1);
    if (!gcValid && !allowWeak) return false;

    output.klass = candidate;
    output.name_ptr = knownNamePointer;
    output.name_off = requiredNameOffset;
    output.gc_off = requiredGCOffset;
    output.weak = !gcValid;
    return true;
}

template <typename OnStrongClass>
static bool ScanClassCandidatesOnline(
    mach_port_t task,
    const std::unordered_set<uintptr_t>& stringAddresses,
    const std::vector<ReadableRange>& candidateRegions,
    const ReadableSnapshot& snapshot,
    uintptr_t preferredNameOffset,
    uintptr_t preferredGCOffset,
    size_t& weakCandidateCount,
    bool& completed,
    const ScanBudget& budget,
    const ScanCursor& resumeCursor,
    ScanCursor& nextCursor,
    OnStrongClass&& onStrongClass) {
    weakCandidateCount = 0;
    completed = false;
    if (task == MACH_PORT_NULL || stringAddresses.empty() || !snapshot ||
        candidateRegions.empty()) {
        completed = candidateRegions.empty();
        return false;
    }

    std::vector<uintptr_t> sortedStrings(stringAddresses.begin(), stringAddresses.end());
    std::sort(sortedStrings.begin(), sortedStrings.end());
    sortedStrings.erase(std::unique(sortedStrings.begin(), sortedStrings.end()),
                        sortedStrings.end());

    std::vector<ClassLayoutPair> layouts;
    if (IsKnownClassLayout(preferredNameOffset, preferredGCOffset)) {
        layouts.push_back({preferredNameOffset, preferredGCOffset});
    }
    for (const auto& known : kKnownClassLayouts) {
        bool exists = false;
        for (const auto& current : layouts) {
            if (current.name_off == known.name_off && current.gc_off == known.gc_off) {
                exists = true;
                break;
            }
        }
        if (!exists) layouts.push_back(known);
    }

    std::unordered_set<CandidateKey, CandidateKeyHash> seen;
    // Smaller reference-scan blocks make deadline checks and resume points more
    // granular on older devices. String scanning keeps its separate 4-MiB blocks.
    constexpr uintptr_t kChunk = 1ULL * 1024ULL * 1024ULL;
    constexpr size_t kMinimumRead = 16ULL * 1024ULL;
    std::vector<uintptr_t> buffer(static_cast<size_t>(kChunk / sizeof(uintptr_t)));
    std::vector<ReadSpan> spans;
    uint64_t bytesReadTotal = 0;
    uint64_t bytesFailedTotal = 0;
    size_t regionsVisited = 0;
    size_t candidatesChecked = 0;
    const auto progressStart = ScanBudget::Clock::now();

    nextCursor = resumeCursor;
    if (resumeCursor.regionIndex >= candidateRegions.size()) {
        completed = true;
        return false;
    }

    for (size_t regionIndex = resumeCursor.regionIndex;
         regionIndex < candidateRegions.size(); ++regionIndex) {
        if (!budget.CanContinue()) {
            nextCursor = {regionIndex, (regionIndex == resumeCursor.regionIndex)
                ? resumeCursor.address : 0};
            break;
        }
        const ReadableRange& region = candidateRegions[regionIndex];
        ++regionsVisited;
        uintptr_t regionEnd = 0;
        if (!SafeAdd(region.base, region.size, regionEnd)) {
            nextCursor = {regionIndex + 1, 0};
            continue;
        }

        uintptr_t address = (regionIndex == resumeCursor.regionIndex &&
                             resumeCursor.address >= region.base &&
                             resumeCursor.address < regionEnd)
            ? resumeCursor.address : region.base;
        const uintptr_t misalignment = address % sizeof(uintptr_t);
        if (misalignment != 0) {
            const uintptr_t adjustment = sizeof(uintptr_t) - misalignment;
            if (!SafeAdd(address, adjustment, address)) {
                nextCursor = {regionIndex + 1, 0};
                continue;
            }
        }
        nextCursor = {regionIndex, address};

        while (address < regionEnd) {
            if (!budget.CanContinue()) {
                nextCursor = {regionIndex, address};
                break;
            }
            const uintptr_t remaining = regionEnd - address;
            uintptr_t requested = std::min(kChunk, remaining);
            requested &= ~(static_cast<uintptr_t>(sizeof(uintptr_t)) - 1);
            if (requested < sizeof(uintptr_t)) break;

            size_t bytesRead = 0;
            const bool anyRead = ReadRemoteAdaptive(
                task, address, buffer.data(), static_cast<size_t>(requested),
                kMinimumRead, spans, bytesRead, budget);
            bytesReadTotal += bytesRead;
            bytesFailedTotal += static_cast<uint64_t>(requested) - bytesRead;

            if (!budget.CanContinue()) {
                nextCursor = {regionIndex, address};
                break; // Re-read this chunk on the next short slice.
            }

            bool abortedByBudget = false;
            const LocalReadView localView{
                reinterpret_cast<const uint8_t*>(buffer.data()), address, &spans};
            if (anyRead) {
                for (const ReadSpan& span : spans) {
                    if (!budget.CanContinue()) {
                        nextCursor = {regionIndex, address};
                        abortedByBudget = true;
                        break;
                    }
                    const size_t alignedStart =
                        (span.offset + sizeof(uintptr_t) - 1) & ~(sizeof(uintptr_t) - 1);
                    if (alignedStart >= span.offset + span.length) continue;
                    const size_t usableLength =
                        (span.offset + span.length - alignedStart) & ~(sizeof(uintptr_t) - 1);
                    if (usableLength < sizeof(uintptr_t)) continue;

                    uintptr_t spanAddress = 0;
                    if (!SafeAdd(address, static_cast<uintptr_t>(alignedStart), spanAddress)) continue;
                    const uintptr_t* words = buffer.data() +
                        (alignedStart / sizeof(uintptr_t));
                    const size_t wordCount = usableLength / sizeof(uintptr_t);

                    for (size_t index = 0; index < wordCount; ++index) {
                        if ((index & 0x3FFFU) == 0 && !budget.CanContinue()) {
                            uintptr_t resumeAddress = 0;
                            if (!SafeAdd(spanAddress,
                                         static_cast<uintptr_t>(index * sizeof(uintptr_t)),
                                         resumeAddress)) resumeAddress = address;
                            nextCursor = {regionIndex, resumeAddress};
                            abortedByBudget = true;
                            break;
                        }
                        const uintptr_t value = words[index];
                        if (!std::binary_search(sortedStrings.begin(), sortedStrings.end(), value)) {
                            continue;
                        }

                        uintptr_t slotOffset = 0;
                        uintptr_t slotAddress = 0;
                        if (!SafeMul(static_cast<uintptr_t>(index), sizeof(uintptr_t), slotOffset) ||
                            !SafeAdd(spanAddress, slotOffset, slotAddress)) {
                            continue;
                        }

                        static constexpr uintptr_t kNameOffsets[] = {0x10, 0x18};
                        for (uintptr_t nameOffset : kNameOffsets) {
                            if (slotAddress < nameOffset) continue;
                            const uintptr_t candidateClass = slotAddress - nameOffset;
                            if ((candidateClass % alignof(uintptr_t)) != 0) continue;
                            CandidateKey key{candidateClass, nameOffset};
                            if (!seen.insert(key).second) continue;

                            bool strongAccepted = false;
                            for (const ClassLayoutPair& layout : layouts) {
                                if (layout.name_off != nameOffset) continue;
                                Il2CppClassCheck strong{};
                                ++candidatesChecked;
                                if (ValidateIl2CppClassAt(
                                        task, candidateClass, value, layout.name_off, layout.gc_off,
                                        stringAddresses, snapshot, localView, strong, false, budget)) {
                                    strongAccepted = true;
                                    if (onStrongClass(strong, localView)) {
                                        completed = false; // Early success, not a full address-space pass.
                                        nextCursor = {regionIndex, address};
                                        Logf("[SCAN] classe validada online: candidates=%zu regioes=%zu/%zu",
                                             candidatesChecked, regionsVisited, candidateRegions.size());
                                        return true;
                                    }
                                    if (!budget.CanContinue()) {
                                        nextCursor = {regionIndex, slotAddress};
                                        abortedByBudget = true;
                                        break;
                                    }
                                }
                            }
                            if (!budget.CanContinue()) {
                                nextCursor = {regionIndex, slotAddress};
                                abortedByBudget = true;
                            }
                            if (abortedByBudget) break;

                            if (!strongAccepted && budget.CanContinue()) {
                                for (const ClassLayoutPair& layout : layouts) {
                                    if (layout.name_off != nameOffset) continue;
                                    Il2CppClassCheck weak{};
                                    if (ValidateIl2CppClassAt(
                                            task, candidateClass, value, layout.name_off, layout.gc_off,
                                            stringAddresses, snapshot, localView, weak, true, budget) &&
                                        weak.weak) {
                                        ++weakCandidateCount;
                                        break;
                                    }
                                }
                            }
                            if (!budget.CanContinue()) {
                                nextCursor = {regionIndex, slotAddress};
                                abortedByBudget = true;
                                break;
                            }
                        }
                        if (abortedByBudget) break;
                    }
                    if (abortedByBudget) break;
                }
            }
            if (abortedByBudget || !budget.CanContinue()) {
                if (nextCursor.regionIndex != regionIndex || nextCursor.address == 0) {
                    nextCursor = {regionIndex, address};
                }
                break; // Never skip unread bytes at a timed-out chunk.
            }

            uintptr_t next = 0;
            if (!SafeAdd(address, requested, next) || next <= address) {
                nextCursor = {regionIndex + 1, 0};
                address = regionEnd;
                break;
            }
            address = next;
            nextCursor = {regionIndex, address};
        }

        if (address >= regionEnd) nextCursor = {regionIndex + 1, 0};
        if (!budget.CanContinue()) break;
        if ((regionsVisited % 128) == 0) {
            const uint64_t elapsed = static_cast<uint64_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(
                    ScanBudget::Clock::now() - progressStart).count());
            Logf("[SCAN] referencias online: regioes=%zu/%zu bytes_ok=%" PRIu64
                 " bytes_falha=%" PRIu64 " candidatos=%zu fracos=%zu elapsed_ms=%" PRIu64,
                 regionsVisited, candidateRegions.size(), bytesReadTotal,
                 bytesFailedTotal, candidatesChecked, weakCandidateCount, elapsed);
        }
    }

    completed = budget.CanContinue() && nextCursor.regionIndex >= candidateRegions.size();
    Logf("[SCAN] referencias online: regioes=%zu/%zu bytes_ok=%" PRIu64
         " bytes_falha=%" PRIu64 " candidatos=%zu fracos=%zu completo=%d elapsed_ms=%" PRIu64,
         regionsVisited, candidateRegions.size(), bytesReadTotal, bytesFailedTotal,
         candidatesChecked, weakCandidateCount, completed ? 1 : 0, budget.ElapsedMs());
    return false;
}

// -----------------------------------------------------------------------------
// Class and MatchGame validation
// -----------------------------------------------------------------------------

static bool ClassNameMatchesFromKlass(
    mach_port_t task,
    uintptr_t klass,
    uintptr_t nameOffset,
    const char* expectedName,
    const ReadableSnapshot& snapshot) {
    if (task == MACH_PORT_NULL || klass == 0 || !expectedName || !snapshot) {
        return false;
    }

    uintptr_t nameField = 0;
    uintptr_t namePointer = 0;
    if (!SafeAdd(klass, nameOffset, nameField) ||
        !FastIsReadable(nameField, snapshot, sizeof(uintptr_t)) ||
        !ReadRemoteValue(task, nameField, namePointer) ||
        namePointer == 0 ||
        !FastIsReadable(namePointer, snapshot)) {
        return false;
    }

    char name[64] = {};
    return ReadCString(task, namePointer, name, sizeof(name), snapshot) &&
           std::strcmp(name, expectedName) == 0;
}


struct SFProbeResult {
    uintptr_t object = 0;
    uintptr_t objectKlass = 0;
    uintptr_t fieldOffset = 0;
    bool matched = false;
    char failStage = 'A';
};

static SFProbeResult TryReadMatchGameCachedOffset(
    mach_port_t task,
    uintptr_t staticFields,
    uintptr_t fieldOffset,
    uintptr_t classNameOffset,
    const ReadableSnapshot& snapshot,
    const ScanBudget& budget) {
    SFProbeResult result{};
    result.failStage = 'A';
    uintptr_t fieldAddress = 0;
    if (!budget.CanContinue() ||
        !SafeAdd(staticFields, fieldOffset, fieldAddress) ||
        !FastIsReadable(fieldAddress, snapshot, sizeof(uintptr_t))) return result;

    result.failStage = 'B';
    uintptr_t object = 0;
    if (!budget.CanContinue() || !ReadRemoteValue(task, fieldAddress, object) ||
        object == 0 || !FastIsWritable(object, snapshot, sizeof(uintptr_t))) return result;

    result.failStage = 'C';
    uintptr_t objectKlass = 0;
    if (!budget.CanContinue() || !ReadRemoteValue(task, object, objectKlass) ||
        objectKlass == 0 || !FastIsReadable(objectKlass, snapshot, 0x20)) return result;

    result.failStage = 'D';
    if (!budget.CanContinue() ||
        !ClassNameMatchesFromKlass(task, objectKlass, classNameOffset,
                                   "MatchGame", snapshot)) return result;

    result.object = object;
    result.objectKlass = objectKlass;
    result.fieldOffset = fieldOffset;
    result.matched = true;
    result.failStage = 'F';
    return result;
}

static SFProbeResult TryReadMatchGameViaSF(
    mach_port_t task,
    uintptr_t staticFields,
    uintptr_t classNameOffset,
    uintptr_t preferredFieldOffset,
    const std::unordered_set<uintptr_t>& matchGameStringAddresses,
    const ReadableSnapshot& snapshot,
    const ScanBudget& budget) {
    SFProbeResult result{};
    result.failStage = 'A';
    if (!budget.CanContinue() || task == MACH_PORT_NULL || staticFields == 0 ||
        !FastIsWritable(staticFields, snapshot, sizeof(uintptr_t))) return result;

    // Do not assume MatchGame is the second static field (+0x8). Read a small,
    // bounded prefix of GameFacade static data once and inspect pointer slots.
    constexpr size_t kStaticWindowBytes = 0x400; // 128 ARM64 pointer slots
    const size_t available = BytesAvailableInRange(
        staticFields, kStaticWindowBytes, snapshot);
    const size_t bytesToRead = std::min(available, kStaticWindowBytes) &
                               ~(sizeof(uintptr_t) - 1);
    if (bytesToRead < sizeof(uintptr_t) ||
        !FastIsWritable(staticFields, snapshot, bytesToRead)) return result;

    std::array<uintptr_t, kStaticWindowBytes / sizeof(uintptr_t)> slots{};
    if (!budget.CanContinue() ||
        !ReadRemote(task, staticFields, slots.data(), bytesToRead)) {
        result.failStage = 'B';
        return result;
    }

    const size_t slotCount = bytesToRead / sizeof(uintptr_t);
    std::vector<size_t> order;
    order.reserve(slotCount);
    auto addPreferred = [&](uintptr_t offset) {
        if ((offset % sizeof(uintptr_t)) != 0 || offset >= bytesToRead) return;
        const size_t index = static_cast<size_t>(offset / sizeof(uintptr_t));
        if (std::find(order.begin(), order.end(), index) == order.end()) {
            order.push_back(index);
        }
    };
    addPreferred(preferredFieldOffset);
    addPreferred(0x8);
    for (size_t index = 0; index < slotCount; ++index) {
        if (std::find(order.begin(), order.end(), index) == order.end()) {
            order.push_back(index);
        }
    }

    std::unordered_set<uintptr_t> seenObjects;
    for (size_t index : order) {
        if (!budget.CanContinue()) return result;
        const uintptr_t object = slots[index];
        if (object == 0 || (object % alignof(uintptr_t)) != 0 ||
            !FastIsReadable(object, snapshot, sizeof(uintptr_t)) ||
            !seenObjects.insert(object).second) continue;

        result.failStage = 'C';
        uintptr_t objectKlass = 0;
        if (!budget.CanContinue() ||
            !ReadRemoteValue(task, object, objectKlass) || objectKlass == 0 ||
            (objectKlass % alignof(uintptr_t)) != 0 ||
            !FastIsReadable(objectKlass, snapshot, 0x20)) continue;

        result.failStage = 'D';
        uintptr_t nameOffsets[2] = {classNameOffset, 0x10};
        if (classNameOffset == 0x10) nameOffsets[1] = 0x18;
        else if (classNameOffset == 0x18) nameOffsets[1] = 0x10;
        for (uintptr_t nameOffset : nameOffsets) {
            if (!budget.CanContinue()) return result;
            uintptr_t nameField = 0;
            uintptr_t namePointer = 0;
            if (!SafeAdd(objectKlass, nameOffset, nameField) ||
                !FastIsReadable(nameField, snapshot, sizeof(uintptr_t)) ||
                !ReadRemoteValue(task, nameField, namePointer) || namePointer == 0) {
                continue;
            }

            bool nameMatches = false;
            if (!matchGameStringAddresses.empty()) {
                nameMatches = matchGameStringAddresses.find(namePointer) !=
                              matchGameStringAddresses.end();
            }
            // The first readonly tier may have stopped after its metadata mapping.
            // A valid class can therefore point at a duplicate string outside the
            // cached hit set; confirm the actual C string before rejecting it.
            if (!nameMatches) {
                nameMatches = ClassNameMatchesFromKlass(
                    task, objectKlass, nameOffset, "MatchGame", snapshot);
            }
            if (!nameMatches) continue;

            result.object = object;
            result.objectKlass = objectKlass;
            result.fieldOffset = static_cast<uintptr_t>(index * sizeof(uintptr_t));
            result.matched = true;
            result.failStage = 'F';
            return result;
        }
    }
    return result;
}

// -----------------------------------------------------------------------------
// Persistent layout cache
// Only structural offsets are stored. No process pointers or heap addresses.
// The cache is scoped to the UnityFramework Mach-O UUID.
// -----------------------------------------------------------------------------

struct PersistCache {
    bool valid = false;
    uintptr_t gfNameOffset = 0;
    uintptr_t gfGCOffset = 0;
    uintptr_t gfClassToStaticFieldsOffset = 0;
    uintptr_t matchGameFieldOffset = 0;
};

#pragma pack(push, 1)
struct PersistCacheDisk {
    uint32_t magic;
    uint32_t version;
    uint8_t unityUUID[16];
    uint64_t gfNameOffset;
    uint64_t gfGCOffset;
    uint64_t gfClassToStaticFieldsOffset;
    uint64_t matchGameFieldOffset;
    uint32_t checksum;
};
#pragma pack(pop)

static constexpr uint32_t kCacheMagic = 0x46464D47; // "FFMG"
static constexpr uint32_t kCacheVersion = 1;

static uint32_t CacheChecksum(const PersistCacheDisk& cache) {
    const uint8_t* bytes = reinterpret_cast<const uint8_t*>(&cache);
    const size_t length = offsetof(PersistCacheDisk, checksum);
    uint32_t hash = 2166136261U;
    for (size_t index = 0; index < length; ++index) {
        hash ^= bytes[index];
        hash *= 16777619U;
    }
    return hash;
}

static std::string CachePath() {
    std::string logPath;
    {
        std::lock_guard<std::mutex> lock(g_LogMutex);
        logPath = g_LogPath;
    }

    const size_t slash = logPath.find_last_of('/');
    if (slash == std::string::npos) return "ff_cache.bin";
    return logPath.substr(0, slash + 1) + "ff_cache.bin";
}

static PersistCache LoadPersistCache() {
    PersistCache output{};
    std::array<uint8_t, 16> currentUUID{};
    if (!CopyUnityUUID(currentUUID)) return output;

    std::ifstream file(CachePath(), std::ios::binary);
    if (!file.is_open()) return output;

    PersistCacheDisk disk{};
    file.read(reinterpret_cast<char*>(&disk), sizeof(disk));
    if (!file || file.peek() != std::ifstream::traits_type::eof()) return output;

    if (disk.magic != kCacheMagic || disk.version != kCacheVersion ||
        std::memcmp(disk.unityUUID, currentUUID.data(), currentUUID.size()) != 0 ||
        disk.checksum != CacheChecksum(disk)) {
        return output;
    }

    const uintptr_t nameOffset = static_cast<uintptr_t>(disk.gfNameOffset);
    const uintptr_t gcOffset = static_cast<uintptr_t>(disk.gfGCOffset);
    const uintptr_t staticFieldsOffset =
        static_cast<uintptr_t>(disk.gfClassToStaticFieldsOffset);
    const uintptr_t matchGameOffset =
        static_cast<uintptr_t>(disk.matchGameFieldOffset);

    if (!IsKnownClassLayout(nameOffset, gcOffset) ||
        !IsKnownStaticFieldsOffset(staticFieldsOffset) ||
        matchGameOffset == 0 || matchGameOffset > 0x100 ||
        (matchGameOffset % alignof(uintptr_t)) != 0) {
        return output;
    }

    output.valid = true;
    output.gfNameOffset = nameOffset;
    output.gfGCOffset = gcOffset;
    output.gfClassToStaticFieldsOffset = staticFieldsOffset;
    output.matchGameFieldOffset = matchGameOffset;
    return output;
}

static void SavePersistCache(const PersistCache& cache) {
    if (!cache.valid ||
        !IsKnownClassLayout(cache.gfNameOffset, cache.gfGCOffset) ||
        !IsKnownStaticFieldsOffset(cache.gfClassToStaticFieldsOffset) ||
        cache.matchGameFieldOffset == 0 || cache.matchGameFieldOffset > 0x100 ||
        (cache.matchGameFieldOffset % alignof(uintptr_t)) != 0) {
        return;
    }

    std::array<uint8_t, 16> currentUUID{};
    if (!CopyUnityUUID(currentUUID)) return;

    PersistCacheDisk disk{};
    disk.magic = kCacheMagic;
    disk.version = kCacheVersion;
    std::memcpy(disk.unityUUID, currentUUID.data(), currentUUID.size());
    disk.gfNameOffset = static_cast<uint64_t>(cache.gfNameOffset);
    disk.gfGCOffset = static_cast<uint64_t>(cache.gfGCOffset);
    disk.gfClassToStaticFieldsOffset =
        static_cast<uint64_t>(cache.gfClassToStaticFieldsOffset);
    disk.matchGameFieldOffset =
        static_cast<uint64_t>(cache.matchGameFieldOffset);
    disk.checksum = CacheChecksum(disk);

    const std::string path = CachePath();
    const std::string temporaryPath = path + ".tmp";
    FILE* file = std::fopen(temporaryPath.c_str(), "wb");
    if (!file) {
        Log("[CACHE] nao foi possivel abrir arquivo temporario");
        return;
    }

    const bool wrote = std::fwrite(&disk, sizeof(disk), 1, file) == 1;
    const bool flushed = std::fflush(file) == 0;
    const bool closed = std::fclose(file) == 0;
    if (!wrote || !flushed || !closed ||
        std::rename(temporaryPath.c_str(), path.c_str()) != 0) {
        std::remove(temporaryPath.c_str());
        Log("[CACHE] falha ao gravar cache de layout");
        return;
    }

    Log("[CACHE] layout salvo (somente offsets + UUID da imagem)");
}

// -----------------------------------------------------------------------------
// FindStaticMatchGame
// -----------------------------------------------------------------------------

struct CandidateTierProgress {
    uint64_t fingerprint = 0;
    ScanCursor cursor{};
    bool completed = false;
};

static std::mutex g_CandidateProgressMutex;
static std::array<CandidateTierProgress, 4> g_CandidateProgress{};

static uint64_t CandidateScanFingerprint(
    mach_port_t task,
    uintptr_t unityBase,
    const std::vector<ReadableRange>& ranges,
    const std::unordered_set<uintptr_t>& stringAddresses,
    uintptr_t preferredNameOffset,
    uintptr_t preferredGCOffset) {
    uint64_t hash = 1469598103934665603ULL;
    auto mix = [&](uint64_t value) {
        for (unsigned int i = 0; i < 8; ++i) {
            hash ^= static_cast<uint8_t>(value & 0xFFU);
            hash *= 1099511628211ULL;
            value >>= 8;
        }
    };
    mix(static_cast<uint64_t>(task));
    mix(static_cast<uint64_t>(unityBase));
    mix(static_cast<uint64_t>(preferredNameOffset));
    mix(static_cast<uint64_t>(preferredGCOffset));
    mix(static_cast<uint64_t>(ranges.size()));
    for (const auto& range : ranges) {
        mix(static_cast<uint64_t>(range.base));
        mix(static_cast<uint64_t>(range.size));
        mix(static_cast<uint64_t>(range.protection));
    }
    std::vector<uintptr_t> sortedStrings(stringAddresses.begin(), stringAddresses.end());
    std::sort(sortedStrings.begin(), sortedStrings.end());
    for (uintptr_t address : sortedStrings) mix(static_cast<uint64_t>(address));
    return hash;
}

// Runtime-only string hints. These are valid only for the same task and UnityBase;
// each address is re-read and compared before reuse. No absolute pointer is persisted.
static std::mutex g_StringHintsMutex;
static mach_port_t g_StringHintsTask = MACH_PORT_NULL;
static uintptr_t g_StringHintsUnityBase = 0;
static std::vector<std::vector<uintptr_t>> g_StringHints;

static std::vector<std::vector<uintptr_t>> GetValidatedStringHints(
    mach_port_t task,
    uintptr_t unityBase,
    const std::vector<std::string>& needles,
    const ReadableSnapshot& snapshot) {
    std::vector<std::vector<uintptr_t>> cached;
    {
        std::lock_guard<std::mutex> lock(g_StringHintsMutex);
        if (g_StringHintsTask != task || g_StringHintsUnityBase != unityBase) {
            g_StringHintsTask = task;
            g_StringHintsUnityBase = unityBase;
            g_StringHints.clear();
        }
        cached = g_StringHints;
    }

    std::vector<std::vector<uintptr_t>> valid(needles.size());
    if (cached.size() != needles.size()) return valid;
    for (size_t i = 0; i < needles.size(); ++i) {
        for (uintptr_t address : cached[i]) {
            if (!FastIsReadable(address, snapshot, needles[i].size() + 1) ||
                !IsCStringBoundaryBefore(task, address, snapshot)) continue;
            char text[64] = {};
            if (needles[i].size() + 1 > sizeof(text)) continue;
            if (ReadCString(task, address, text, sizeof(text), snapshot) &&
                std::strcmp(text, needles[i].c_str()) == 0) {
                valid[i].push_back(address);
            }
        }
        std::sort(valid[i].begin(), valid[i].end());
        valid[i].erase(std::unique(valid[i].begin(), valid[i].end()), valid[i].end());
    }
    return valid;
}

static void SaveStringHints(mach_port_t task,
                            uintptr_t unityBase,
                            const std::vector<std::vector<uintptr_t>>& hits) {
    std::lock_guard<std::mutex> lock(g_StringHintsMutex);
    g_StringHintsTask = task;
    g_StringHintsUnityBase = unityBase;
    g_StringHints = hits;
}

uintptr_t FindStaticMatchGame() {
    static std::mutex retryMutex;
    static ScanBudget::Clock::time_point nextRetry{};
    static mach_port_t retryTask = MACH_PORT_NULL;

    const mach_port_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) {
        Log("[-] FindStaticMatchGame: task port indisponivel");
        return 0;
    }
    const uintptr_t unityBaseAddr = GetUnityBase();

    const auto callNow = ScanBudget::Clock::now();
    {
        std::lock_guard<std::mutex> lock(retryMutex);
        if (retryTask != task) {
            retryTask = task;
            nextRetry = {};
        }
        if (callNow < nextRetry) return 0;
    }

    ScanBudget budget{};
    auto failWithCooldown = [&](const char* reason, bool timedOut) -> uintptr_t {
        Logf("[-] FindStaticMatchGame: %s elapsed_ms=%" PRIu64,
             reason, budget.ElapsedMs());
        std::lock_guard<std::mutex> lock(retryMutex);
        retryTask = task;
        nextRetry = ScanBudget::Clock::now() +
                    (timedOut ? std::chrono::seconds(3) : std::chrono::seconds(12));
        return 0;
    };

    ReadableSnapshot snapshot = GetCachedReadableRanges(task, false, &budget);
    if (!snapshot || snapshot->empty()) {
        if (!budget.CanContinue()) {
            return failWithCooldown(budget.TimedOut() ? "limite de tempo na enumeracao de regioes" :
                                                       "scan cancelado", budget.TimedOut());
        }
        return failWithCooldown("nenhuma regiao legivel", false);
    }

    const PersistCache diskCache = LoadPersistCache();
    const FacadeCache memoryCache = GetFacadeCache();

    // Fastest path: a current-session cache is accepted only after the full
    // GameFacade -> static_fields -> MatchGame -> klass/name relationship checks.
    if (memoryCache.static_fields != 0 && memoryCache.class_ptr != 0) {
        std::vector<uintptr_t> nameOffsets;
        if (memoryCache.name_off != 0) nameOffsets.push_back(memoryCache.name_off);
        else nameOffsets = {0x10, 0x18};

        std::vector<uintptr_t> matchOffsets;
        if (memoryCache.match_game_field_off != 0) matchOffsets.push_back(memoryCache.match_game_field_off);
        if (std::find(matchOffsets.begin(), matchOffsets.end(), 0x8) == matchOffsets.end()) {
            matchOffsets.push_back(0x8);
        }

        for (uintptr_t nameOffset : nameOffsets) {
            if (!ClassNameMatchesFromKlass(task, memoryCache.class_ptr, nameOffset,
                                           "GameFacade", snapshot)) continue;
            if (memoryCache.class_to_static_fields_off != 0) {
                uintptr_t sfField = 0, sfCheck = 0;
                if (!SafeAdd(memoryCache.class_ptr, memoryCache.class_to_static_fields_off, sfField) ||
                    !FastIsReadable(sfField, snapshot, sizeof(uintptr_t)) ||
                    !ReadRemoteValue(task, sfField, sfCheck) ||
                    sfCheck != memoryCache.static_fields) continue;
            }
            for (uintptr_t matchOffset : matchOffsets) {
                const SFProbeResult probe = TryReadMatchGameCachedOffset(
                    task, memoryCache.static_fields, matchOffset, nameOffset,
                    snapshot, budget);
                if (!probe.matched) continue;
                SetFacadeCache(memoryCache.static_fields, memoryCache.class_ptr,
                               nameOffset, memoryCache.gc_off,
                               memoryCache.class_to_static_fields_off, matchOffset);
                SetStaticMatchGame(probe.object);
                Log("[CACHE] hit em memoria validado");
                std::lock_guard<std::mutex> lock(retryMutex);
                nextRetry = {};
                return probe.object;
            }
        }

        SetFacadeCache(0, 0);
        InvalidateReadableRangesCache();
        snapshot = GetCachedReadableRanges(task, true, &budget);
        if (!snapshot || snapshot->empty()) {
            return failWithCooldown(budget.TimedOut() ? "limite de tempo atualizando snapshot" :
                                                       "snapshot atualizado indisponivel",
                                    budget.TimedOut());
        }
        Log("[CACHE] ponteiros da sessao invalidados; snapshot atualizado");
    }

    std::vector<ReadableRange> writableRanges;
    std::vector<ReadableRange> nonWritableRanges;
    SplitReadableRanges(snapshot, writableRanges, nonWritableRanges);
    uint64_t writableBytes = 0;
    uint64_t nonWritableBytes = 0;
    for (const auto& range : writableRanges) {
        if (range.size <= UINT64_MAX - writableBytes) writableBytes += range.size;
    }
    for (const auto& range : nonWritableRanges) {
        if (range.size <= UINT64_MAX - nonWritableBytes) nonWritableBytes += range.size;
    }
    Logf("[SCAN] regioes=%zu writable=%zu (%.1f MiB) readonly=%zu (%.1f MiB); limite=45s por fatia",
         snapshot->size(), writableRanges.size(),
         static_cast<double>(writableBytes) / (1024.0 * 1024.0),
         nonWritableRanges.size(),
         static_cast<double>(nonWritableBytes) / (1024.0 * 1024.0));

    const std::vector<std::string> needles = {"GameFacade", "MatchGame"};
    std::vector<std::vector<uintptr_t>> stringHits = GetValidatedStringHints(
        task, unityBaseAddr, needles, snapshot);
    const bool cachedGameFacade = !stringHits.empty() && !stringHits[0].empty();
    if (cachedGameFacade) {
        Logf("[CACHE] string hints revalidados: GameFacade=%zu MatchGame=%zu",
             stringHits[0].size(), stringHits.size() > 1 ? stringHits[1].size() : 0);
    }

    std::vector<ReadableRange> readonlyPriority, readonlyRemainder;
    PrioritizeRangesByUnityDistance(nonWritableRanges, unityBaseAddr,
                                    readonlyPriority, readonlyRemainder);
    std::vector<ReadableRange> orderedReadonly;
    orderedReadonly.reserve(nonWritableRanges.size());
    orderedReadonly.insert(orderedReadonly.end(), readonlyPriority.begin(), readonlyPriority.end());
    orderedReadonly.insert(orderedReadonly.end(), readonlyRemainder.begin(), readonlyRemainder.end());

    size_t readonlyRegionsScanned = 0;
    bool stringsComplete = false; // true only when this attempt scanned every selected range.
    if (cachedGameFacade) {
        // These addresses were re-read and validated for this task/UnityBase. Do not
        // reread the same first metadata mapping on every 45-second resume slice.
        // MatchGame validation has a direct C-string fallback for unseen duplicates.
        readonlyRegionsScanned = orderedReadonly.size();
        Log("[CACHE] hints readonly revalidados; repeticao da busca de strings ignorada");
    }
    if (!cachedGameFacade && !orderedReadonly.empty()) {
        // Stop after the first complete mapping that contains GameFacade. Large
        // nearby regions are deliberately eligible; this matches the prior log.
        const auto initialStringSeeds = stringHits;
        const StringScanResult result = ScanStringsMulti(
            task, orderedReadonly, needles, stringHits, budget,
            "strings-readonly-priority", &initialStringSeeds, 0);
        readonlyRegionsScanned = result.regionsVisited;
        stringsComplete = result.completed;
    }

    if (stringHits.size() != needles.size()) stringHits.resize(needles.size());
    if (stringHits[0].empty() && !writableRanges.empty() && budget.CanContinue()) {
        std::vector<ReadableRange> writablePriority, writableRemainder;
        PrioritizeRangesByUnityDistance(writableRanges, unityBaseAddr,
                                        writablePriority, writableRemainder);
        std::vector<ReadableRange> orderedWritable;
        orderedWritable.reserve(writableRanges.size());
        orderedWritable.insert(orderedWritable.end(), writablePriority.begin(), writablePriority.end());
        orderedWritable.insert(orderedWritable.end(), writableRemainder.begin(), writableRemainder.end());
        const auto writableStringSeeds = stringHits;
        const StringScanResult result = ScanStringsMulti(
            task, orderedWritable, needles, stringHits, budget,
            "strings-writable-fallback", &writableStringSeeds, 0);
        if (!result.completed && !budget.CanContinue()) {
            SaveStringHints(task, unityBaseAddr, stringHits);
            return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s na busca de strings writable" :
                                                       "scan cancelado", budget.TimedOut());
        }
    }

    NormalizeStringHits(stringHits);
    LogStringHitDetails("strings-final", "GameFacade", stringHits[0], *snapshot, unityBaseAddr);
    LogStringHitDetails("strings-final", "MatchGame", stringHits[1], *snapshot, unityBaseAddr);
    SaveStringHints(task, unityBaseAddr, stringHits);
    if (!budget.CanContinue()) {
        return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s na busca de strings" :
                                                   "scan cancelado", budget.TimedOut());
    }
    if (stringHits[0].empty()) {
        return failWithCooldown("GameFacade nao encontrado nas regioes legiveis", false);
    }

    auto makeStringSet = [&]() {
        return std::unordered_set<uintptr_t>(stringHits[0].begin(), stringHits[0].end());
    };
    std::unordered_set<uintptr_t> gameFacadeStringSet = makeStringSet();
    std::unordered_set<uintptr_t> matchGameStringSet(
        stringHits[1].begin(), stringHits[1].end());
    Logf("[SCAN] strings utilizaveis: GameFacade=%zu MatchGame=%zu readonly_completo=%d",
         stringHits[0].size(), stringHits[1].size(), stringsComplete ? 1 : 0);

    const uintptr_t preferredNameOffset = diskCache.valid ? diskCache.gfNameOffset : 0;
    const uintptr_t preferredGCOffset = diskCache.valid ? diskCache.gfGCOffset : 0;

    // One candidate is accepted only after its complete static_fields chain is
    // validated. A strong-but-unrelated GameFacade candidate never stops the scan.
    auto tryCandidateTier = [&](const std::vector<ReadableRange>& candidateRanges,
                                const char* tierLabel,
                                size_t tierIndex) -> uintptr_t {
        if (candidateRanges.empty() || !budget.CanContinue()) return 0;
        Logf("[SCAN] referencias online tier=%s regioes=%zu", tierLabel, candidateRanges.size());
        size_t weakCandidates = 0;
        bool completed = false;
        uintptr_t foundObject = 0;
        const uint64_t fingerprint = CandidateScanFingerprint(
            task, unityBaseAddr, candidateRanges, gameFacadeStringSet,
            preferredNameOffset, preferredGCOffset);
        ScanCursor resumeCursor{};
        {
            std::lock_guard<std::mutex> progressLock(g_CandidateProgressMutex);
            CandidateTierProgress& progress = g_CandidateProgress[tierIndex];
            if (progress.fingerprint != fingerprint) {
                progress.fingerprint = fingerprint;
                progress.cursor = {};
                progress.completed = false;
            }
            if (progress.completed) {
                Logf("[CACHE] tier=%s ja concluido para este snapshot", tierLabel);
                return 0;
            }
            resumeCursor = progress.cursor;
        }
        ScanCursor nextCursor{};

        const bool found = ScanClassCandidatesOnline(
            task, gameFacadeStringSet, candidateRanges, snapshot,
            preferredNameOffset, preferredGCOffset, weakCandidates, completed,
            budget, resumeCursor, nextCursor,
            [&](const Il2CppClassCheck& gameFacade,
                const LocalReadView& localView) -> bool {
                Logf("[CANDIDATE] GameFacade class=0x%" PRIxPTR
                     " nameOff=0x%" PRIxPTR " gcOff=0x%" PRIxPTR,
                     gameFacade.klass, gameFacade.name_off, gameFacade.gc_off);
                std::vector<uintptr_t> staticFieldsOffsets;
                const bool cacheLayoutMatches = diskCache.valid &&
                    gameFacade.name_off == diskCache.gfNameOffset &&
                    gameFacade.gc_off == diskCache.gfGCOffset;
                if (cacheLayoutMatches &&
                    IsKnownStaticFieldsOffset(diskCache.gfClassToStaticFieldsOffset)) {
                    staticFieldsOffsets.push_back(diskCache.gfClassToStaticFieldsOffset);
                }
                for (uintptr_t offset : kStaticFieldsOffsets) {
                    if (std::find(staticFieldsOffsets.begin(), staticFieldsOffsets.end(), offset) ==
                        staticFieldsOffsets.end()) staticFieldsOffsets.push_back(offset);
                }

                for (uintptr_t staticFieldsOffset : staticFieldsOffsets) {
                    if (!budget.CanContinue()) return false;
                    uintptr_t sfField = 0, staticFields = 0;
                    if (!SafeAdd(gameFacade.klass, staticFieldsOffset, sfField)) continue;
                    if (!ReadLocalPointer(localView, sfField, staticFields) &&
                        (!budget.CanContinue() ||
                         !ReadRemoteValue(task, sfField, staticFields))) continue;
                    if (staticFields == 0 ||
                        !FastIsWritable(staticFields, snapshot, sizeof(uintptr_t))) continue;

                    const SFProbeResult probe = TryReadMatchGameViaSF(
                        task, staticFields, gameFacade.name_off,
                        cacheLayoutMatches ? diskCache.matchGameFieldOffset : 0,
                        matchGameStringSet, snapshot, budget);
                    Logf("[PROBE] tier=%s class=0x%" PRIxPTR
                         " sfOff=0x%" PRIxPTR " sf=0x%" PRIxPTR
                         " mgOff=0x%" PRIxPTR " object=0x%" PRIxPTR
                         " stage=%c result=%s",
                         tierLabel, gameFacade.klass, staticFieldsOffset,
                         staticFields, probe.fieldOffset, probe.object,
                         probe.failStage, probe.matched ? "MATCH" : "no");
                    if (!probe.matched) {
                        if (!budget.CanContinue()) return false;
                        continue;
                    }

                    SetFacadeCache(staticFields, gameFacade.klass,
                                   gameFacade.name_off, gameFacade.gc_off,
                                   staticFieldsOffset, probe.fieldOffset);
                    PersistCache newCache{};
                    newCache.valid = true;
                    newCache.gfNameOffset = gameFacade.name_off;
                    newCache.gfGCOffset = gameFacade.gc_off;
                    newCache.gfClassToStaticFieldsOffset = staticFieldsOffset;
                    newCache.matchGameFieldOffset = probe.fieldOffset;
                    SavePersistCache(newCache);
                    SetStaticMatchGame(probe.object);
                    foundObject = probe.object;
                    Logf("[+] MatchGame validado online: object=0x%" PRIxPTR
                         " GameFacade=0x%" PRIxPTR " sfOff=0x%" PRIxPTR
                         " mgOff=0x%" PRIxPTR " tier=%s elapsed_ms=%" PRIu64,
                         probe.object, gameFacade.klass, staticFieldsOffset,
                         probe.fieldOffset, tierLabel, budget.ElapsedMs());
                    return true;
                }
                return false;
            });

        {
            std::lock_guard<std::mutex> progressLock(g_CandidateProgressMutex);
            CandidateTierProgress& progress = g_CandidateProgress[tierIndex];
            if (found) {
                progress.cursor = {};
                progress.completed = false;
            } else if (completed) {
                progress.cursor = {};
                progress.completed = true;
            } else {
                progress.cursor = nextCursor;
                progress.completed = false;
            }
        }

        Logf("[SCAN] tier=%s completo=%d candidatos_fracos=%zu resume_region=%zu resume_addr=0x%" PRIxPTR,
             tierLabel, completed ? 1 : 0, weakCandidates,
             nextCursor.regionIndex, nextCursor.address);
        return found ? foundObject : 0;
    };

    std::vector<ReadableRange> writablePriority, writableRemainder;
    PrioritizeRangesByUnityDistance(writableRanges, unityBaseAddr,
                                    writablePriority, writableRemainder);
    uintptr_t found = tryCandidateTier(writablePriority, "writable-near-unity", 0);
    if (found != 0) {
        std::lock_guard<std::mutex> lock(retryMutex);
        nextRetry = {};
        return found;
    }
    if (!budget.CanContinue()) {
        SaveStringHints(task, unityBaseAddr, stringHits);
        return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s no tier writable prioritario" :
                                                   "scan cancelado", budget.TimedOut());
    }

    found = tryCandidateTier(writableRemainder, "writable-restante", 1);
    if (found != 0) {
        std::lock_guard<std::mutex> lock(retryMutex);
        nextRetry = {};
        return found;
    }
    if (!budget.CanContinue()) {
        SaveStringHints(task, unityBaseAddr, stringHits);
        return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s no tier writable restante" :
                                                   "scan cancelado", budget.TimedOut());
    }

    // Fallback: when the first string-bearing mapping was not enough, continue
    // through the unread readonly mappings, preserving already found addresses.
    bool addedStringHits = false;
    if (readonlyRegionsScanned < orderedReadonly.size() && budget.CanContinue()) {
        std::vector<ReadableRange> unreadReadonly(
            orderedReadonly.begin() + static_cast<std::ptrdiff_t>(readonlyRegionsScanned),
            orderedReadonly.end());
        const auto previousGF = stringHits[0];
        const auto seedStringHits = stringHits;
        const StringScanResult fallbackStrings = ScanStringsMulti(
            task, unreadReadonly, needles, stringHits, budget,
            "strings-readonly-remainder", &seedStringHits, -1);
        NormalizeStringHits(stringHits);
        addedStringHits = stringHits[0].size() > previousGF.size();
        stringsComplete = fallbackStrings.completed;
        LogStringHitDetails("strings-fallback-final", "GameFacade", stringHits[0], *snapshot, unityBaseAddr);
        LogStringHitDetails("strings-fallback-final", "MatchGame", stringHits[1], *snapshot, unityBaseAddr);
        SaveStringHints(task, unityBaseAddr, stringHits);
        if (addedStringHits && budget.CanContinue()) {
            gameFacadeStringSet = makeStringSet();
            // Only the smaller near-Unity writable tier is retried first; the
            // full remainder remains available immediately afterward.
            found = tryCandidateTier(writablePriority, "writable-retry-extra-strings", 0);
            if (found != 0) {
                std::lock_guard<std::mutex> lock(retryMutex);
                nextRetry = {};
                return found;
            }
            if (!budget.CanContinue()) {
                return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s no retry de strings" :
                                                           "scan cancelado", budget.TimedOut());
            }
        }
    }

    // Final reference fallback. The string-bearing mapping is only a hint; the
    // Il2CppClass object may be in a different readable mapping.
    found = tryCandidateTier(readonlyPriority, "readonly-near-unity", 2);
    if (found != 0) {
        std::lock_guard<std::mutex> lock(retryMutex);
        nextRetry = {};
        return found;
    }
    if (!budget.CanContinue()) {
        return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s no tier readonly prioritario" :
                                                   "scan cancelado", budget.TimedOut());
    }

    found = tryCandidateTier(readonlyRemainder, "readonly-restante", 3);
    if (found != 0) {
        std::lock_guard<std::mutex> lock(retryMutex);
        nextRetry = {};
        return found;
    }

    SaveStringHints(task, unityBaseAddr, stringHits);
    if (!budget.CanContinue()) {
        return failWithCooldown(budget.TimedOut() ? "limite da fatia de 45s na busca de referencias" :
                                                   "scan cancelado", budget.TimedOut());
    }
    return failWithCooldown("nenhum par GameFacade/static_fields/MatchGame validado", false);
}

void DumpCameraOffsets() {
    // Os getters da camera sao resolvidos por RVA; nao ha offsets de struct
    // confiaveis para extrair deste scanner.
}


// Direct remote C-string read for the hot validation path. It performs no
// vm_region_64 walk. The fast path reads the whole bounded buffer once; if a
// read crosses a mapping boundary, the fallback reads bytes until NUL.
static bool ReadCStringDirect(mach_port_t task,
                              uintptr_t address,
                              char* output,
                              size_t capacity) {
    if (task == MACH_PORT_NULL || address == 0 || !output || capacity < 2) {
        return false;
    }

    std::memset(output, 0, capacity);
    if (ReadRemote(task, address, output, capacity)) {
        return std::memchr(output, '\0', capacity) != nullptr;
    }

    std::memset(output, 0, capacity);
    for (size_t index = 0; index < capacity; ++index) {
        uintptr_t current = 0;
        if (!SafeAdd(address, static_cast<uintptr_t>(index), current)) return false;
        char value = 0;
        if (!ReadRemote(task, current, &value, sizeof(value))) return false;
        output[index] = value;
        if (value == '\0') return true;
    }
    return false;
}

static bool ClassNameMatchesFromKlassDirect(mach_port_t task,
                                            uintptr_t klass,
                                            uintptr_t nameOffset,
                                            const char* expectedName) {
    if (task == MACH_PORT_NULL || klass == 0 || nameOffset == 0 ||
        expectedName == nullptr) {
        return false;
    }

    uintptr_t nameField = 0;
    uintptr_t namePointer = 0;
    if (!SafeAdd(klass, nameOffset, nameField) ||
        !ReadRemoteValue(task, nameField, namePointer) || namePointer == 0) {
        return false;
    }

    char name[64] = {};
    return ReadCStringDirect(task, namePointer, name, sizeof(name)) &&
           std::strcmp(name, expectedName) == 0;
}

static void InvalidateMatchGameSessionState() {
    SetStaticMatchGame(0);
    SetFacadeCache(0, 0);
    InvalidateReadableRangesCache();
}

// Cheap session check used by HackLoop to discard a MatchGame object after
// scene transitions or object recreation. It does not enumerate VM regions.
bool IsMatchGameObjectValid(uintptr_t object) {
    const mach_port_t task = GetTaskPort();
    if (task == MACH_PORT_NULL || object == 0) return false;

    const FacadeCache cache = GetFacadeCache();
    if (cache.static_fields == 0 || cache.class_ptr == 0 ||
        cache.name_off == 0 || cache.class_to_static_fields_off == 0 ||
        cache.match_game_field_off == 0) {
        InvalidateMatchGameSessionState();
        return false;
    }

    // Revalidate the owning GameFacade class and its static_fields pointer.
    if (!ClassNameMatchesFromKlassDirect(
            task, cache.class_ptr, cache.name_off, "GameFacade")) {
        InvalidateMatchGameSessionState();
        return false;
    }

    uintptr_t staticFieldsField = 0;
    uintptr_t currentStaticFields = 0;
    if (!SafeAdd(cache.class_ptr, cache.class_to_static_fields_off,
                 staticFieldsField) ||
        !ReadRemoteValue(task, staticFieldsField, currentStaticFields) ||
        currentStaticFields != cache.static_fields) {
        InvalidateMatchGameSessionState();
        return false;
    }

    // Confirm that the object's address is still the value in the cached slot.
    uintptr_t matchGameField = 0;
    uintptr_t currentObject = 0;
    if (!SafeAdd(cache.static_fields, cache.match_game_field_off,
                 matchGameField) ||
        !ReadRemoteValue(task, matchGameField, currentObject) ||
        currentObject != object) {
        InvalidateMatchGameSessionState();
        return false;
    }

    // Finally validate the object's own klass/name, not just its readability.
    uintptr_t objectKlass = 0;
    if (!ReadRemoteValue(task, object, objectKlass) || objectKlass == 0) {
        InvalidateMatchGameSessionState();
        return false;
    }

    const bool valid =
        ClassNameMatchesFromKlassDirect(
            task, objectKlass, cache.name_off, "MatchGame");
    if (!valid) InvalidateMatchGameSessionState();
    return valid;
}
