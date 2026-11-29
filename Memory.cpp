// Memory.cpp — FFExternal V15.3.5
#include "hack.hpp"
#include <mach/mach.h>
#include <mach/task_info.h>
#include <mach/vm_region.h>
#include <mach-o/dyld_images.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <utility>
#include <vector>

static task_t g_task = MACH_PORT_NULL;
static std::mutex g_taskMutex;

std::atomic<uint64_t> g_unityBase{0};
std::atomic<uint64_t> g_gameFacade{0};
std::atomic<uint64_t> g_matchGame{0};

static FILE* g_logFile = nullptr;
static std::mutex g_logMutex;

void SetLogFile(FILE* f) { std::lock_guard<std::mutex> lk(g_logMutex); g_logFile = f; }

// Ligação externa — declarada em hack.hpp, usada por hack.cpp e demais TUs.
void Log(const char* fmt, ...) {
    std::lock_guard<std::mutex> lk(g_logMutex);
    FILE* f = g_logFile ? g_logFile : stderr;
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap); fflush(f);
}

static inline uint64_t NowMs() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

void SetTaskPort(task_t t) { std::lock_guard<std::mutex> lk(g_taskMutex); g_task = t; }
task_t GetTaskPort() { std::lock_guard<std::mutex> lk(g_taskMutex); return g_task; }

uint64_t SafeAdd(uint64_t a, uint64_t b) { uint64_t r; return __builtin_add_overflow(a, b, &r) ? 0 : r; }
uint64_t SafeSub(uint64_t a, uint64_t b) { return b > a ? 0 : a - b; }
uint64_t SafeMul(uint64_t a, uint64_t b) { uint64_t r; return __builtin_mul_overflow(a, b, &r) ? 0 : r; }

static bool ReadMemoryRaw(task_t task, uint64_t addr, void* buf, uint64_t size) {
    if (task == MACH_PORT_NULL || !buf || size == 0 || size > 0x40000000ULL) return false;
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(task,
                                              (mach_vm_address_t)addr,
                                              (mach_vm_size_t)size,
                                              (mach_vm_address_t)(uintptr_t)buf,
                                              &got);
    return kr == KERN_SUCCESS && got == (mach_vm_size_t)size;
}

static bool WriteMemoryRaw(task_t task, uint64_t addr, const void* buf, uint64_t size) {
    if (task == MACH_PORT_NULL || !buf || size == 0 || size > 0x10000000ULL) return false;
    kern_return_t kr = mach_vm_write(task,
                                     (mach_vm_address_t)addr,
                                     (vm_offset_t)(uintptr_t)buf,
                                     (mach_msg_type_number_t)size);
    return kr == KERN_SUCCESS;
}

bool ReadMemory(uint64_t addr, void* buf, size_t size) {
    return ReadMemoryRaw(GetTaskPort(), addr, buf, size);
}
bool WriteMemory(uint64_t addr, const void* buf, size_t size) {
    return WriteMemoryRaw(GetTaskPort(), addr, buf, size);
}

static std::shared_ptr<const std::vector<ReadableRange>> g_ranges;
static uint64_t g_rangesTs = 0;
static std::mutex g_rangesMutex;

static void WalkRegions(task_t task, std::vector<ReadableRange>& out) {
    out.clear();
    if (task == MACH_PORT_NULL) return;
    mach_vm_address_t cursor = 0;
    for (;;) {
        mach_vm_address_t rAddr = cursor;
        mach_vm_size_t rSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(task, &rAddr, &rSize,
                                          VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &cnt, &obj);
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (kr != KERN_SUCCESS || rSize == 0) break;

        ReadableRange r{
            (uint64_t)rAddr,
            (uint64_t)rSize,
            info.protection,
            (info.protection & VM_PROT_READ) != 0,
            (info.protection & VM_PROT_WRITE) != 0,
            (info.protection & VM_PROT_EXECUTE) != 0
        };
        if (r.readable) out.push_back(r);

        uint64_t next = SafeAdd((uint64_t)rAddr, (uint64_t)rSize);
        if (!next || next <= (uint64_t)rAddr) break;
        cursor = (mach_vm_address_t)next;
    }
}

static std::shared_ptr<const std::vector<ReadableRange>> GetReadableRanges() {
    std::lock_guard<std::mutex> lk(g_rangesMutex);
    uint64_t now = NowMs();
    if (!g_ranges || (now - g_rangesTs) > 30000) {
        auto v = std::make_shared<std::vector<ReadableRange>>();
        WalkRegions(GetTaskPort(), *v);
        g_ranges = v;
        g_rangesTs = now;
    }
    return g_ranges;
}

void InvalidateReadableRangesCache() {
    std::lock_guard<std::mutex> lk(g_rangesMutex);
    g_ranges.reset();
    g_rangesTs = 0;
}

static uint64_t FindUnityBaseFromDyld(task_t task) {
    struct task_dyld_info dyldInfo;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    if (task_info(task, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count) != KERN_SUCCESS) return 0;

    uint64_t allAddr = (uint64_t)dyldInfo.all_image_info_addr;
    if (!allAddr) return 0;

    uint32_t infoArrayCount = 0;
    uint64_t infoArray = 0;
    if (!ReadMemoryRaw(task, allAddr + 0x4, &infoArrayCount, 4)) return 0;
    if (!ReadMemoryRaw(task, allAddr + 0x8, &infoArray, 8)) return 0;
    if (!infoArray || infoArrayCount == 0 || infoArrayCount > 0x4000) return 0;

    uint64_t best = 0;
    for (uint32_t i = 0; i < infoArrayCount; ++i) {
        uint64_t imgAddr = 0, pathPtr = 0;
        uint64_t entry = infoArray + (uint64_t)i * 24;
        if (!ReadMemoryRaw(task, entry, &imgAddr, 8) ||
            !ReadMemoryRaw(task, entry + 8, &pathPtr, 8)) continue;
        if (!imgAddr || !pathPtr) continue;

        char path[512];
        memset(path, 0, sizeof(path));
        if (!ReadMemoryRaw(task, pathPtr, path, sizeof(path) - 1)) continue;
        if (strstr(path, "UnityFramework") && (!best || imgAddr < best)) best = imgAddr;
    }
    return best;
}

bool FindUnityBase(uint64_t& outBase) {
    uint64_t cached = g_unityBase.load();
    if (cached) { outBase = cached; return true; }

    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    uint64_t base = FindUnityBaseFromDyld(task);
    if (!base) return false;

    g_unityBase.store(base);
    Log("[+] UnityFramework: base=0x%llx\n", (unsigned long long)base);
    outBase = base;
    return true;
}

static uint64_t FindStringAddressInMemory(const char* needle, uint64_t deadlineMs) {
    if (!needle || !*needle) return 0;
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return 0;

    auto ranges = GetReadableRanges();
    if (!ranges || ranges->empty()) return 0;

    std::vector<ReadableRange> ordered;
    for (const auto& r : *ranges) if (!r.writable) ordered.push_back(r);
    for (const auto& r : *ranges) if (r.writable) ordered.push_back(r);

    const size_t CHUNK = 4 * 1024 * 1024;
    std::vector<uint8_t> buf(CHUNK);
    const size_t nl = strlen(needle);

    for (const auto& r : ordered) {
        if (NowMs() > deadlineMs) return 0;
        if (r.size < nl || r.size > 0x40000000ULL) continue;

        uint64_t off = 0;
        while (off < r.size) {
            if (NowMs() > deadlineMs) return 0;

            size_t toRead = (size_t)std::min<uint64_t>(CHUNK, r.size - off);
            if (!toRead) break;

            if (!ReadMemoryRaw(task, r.base + off, buf.data(), toRead)) { off += toRead; continue; }

            if (toRead >= nl) {
                const uint8_t* end = buf.data() + (toRead - nl);
                const uint8_t* p = buf.data();
                while (p <= end) {
                    const void* hit = memchr(p, (uint8_t)needle[0], (size_t)(end - p) + 1);
                    if (!hit) break;
                    const uint8_t* hp = (const uint8_t*)hit;
                    if (memcmp(hp, needle, nl) == 0) {
                        return r.base + off + (uint64_t)(hp - buf.data());
                    }
                    p = hp + 1;
                }
            }
            off += toRead;
        }
    }
    return 0;
}

static bool FindQwordInMemory(uint64_t target, uint64_t deadlineMs, uint64_t& outAddr) {
    outAddr = 0;
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    auto ranges = GetReadableRanges();
    if (!ranges || ranges->empty()) return false;

    std::vector<ReadableRange> ordered;
    for (const auto& r : *ranges) if (r.writable) ordered.push_back(r);
    for (const auto& r : *ranges) if (!r.writable) ordered.push_back(r);

    const size_t CHUNK = 8 * 1024 * 1024;
    std::vector<uint64_t> qbuf(CHUNK / 8);

    for (const auto& r : ordered) {
        if (NowMs() > deadlineMs) return false;
        if (r.size < 8 || r.size > 0x40000000ULL) continue;

        uint64_t off = 0;
        while (off < r.size) {
            if (NowMs() > deadlineMs) return false;

            uint64_t abs = r.base + off;
            if (abs & 7ULL) { off += (8 - (abs & 7ULL)); continue; }

            uint64_t remain = r.size - off;
            size_t toRead = (size_t)std::min<uint64_t>(CHUNK, remain) & ~(size_t)7;
            if (toRead < 8) break;

            if (!ReadMemoryRaw(task, abs, qbuf.data(), toRead)) { off += toRead; continue; }

            size_t nq = toRead / 8;
            for (size_t i = 0; i < nq; ++i) {
                if (qbuf[i] == target) {
                    outAddr = abs + (uint64_t)i * 8;
                    return true;
                }
            }
            off += toRead;
        }
    }
    return false;
}

static bool ValidateMatchGame(uint64_t mg) {
    if (!mg || mg < 0x100000000ULL) return false;
    uint64_t m = 0;
    return ReadMemory(mg + 0x90, &m, 8) && m > 0x100000000ULL;
}

static bool ResolveGameFacadeFromNamePtr(uint64_t namePtrAddr,
                                         uint64_t& classBase,
                                         uint64_t& staticFields) {
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    static const uint64_t nameOffsets[] = { 0x10, 0x18, 0x08, 0x20 };
    static const uint64_t sfOffsets[] = {
        0xB8, 0xB0, 0xC0, 0xA8, 0xC8, 0xD0, 0xD8, 0xE0, 0xE8,
        0x08, 0x10, 0x18, 0x20
    };

    for (uint64_t nOff : nameOffsets) {
        uint64_t cb = SafeSub(namePtrAddr, nOff);
        if (!cb) continue;

        for (uint64_t sfOff : sfOffsets) {
            uint64_t sfAddr = SafeAdd(cb, sfOff);
            if (!sfAddr) continue;

            uint64_t sf = 0;
            if (!ReadMemoryRaw(task, sfAddr, &sf, 8) || !sf || sf < 0x100000000ULL) continue;

            uint64_t curGame = 0, curMatch = 0;
            if (!ReadMemoryRaw(task, sf + 0x0, &curGame, 8) ||
                !ReadMemoryRaw(task, sf + 0x8, &curMatch, 8)) continue;
            if (!curMatch || !ValidateMatchGame(curMatch)) continue;

            classBase = cb;
            staticFields = sf;
            return true;
        }
    }
    return false;
}

uint64_t FindStaticMatchGame() {
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) {
        Log("[-] FindStaticMatchGame: task port indisponivel\n");
        return 0;
    }

    uint64_t cachedGf = g_gameFacade.load();
    if (cachedGf) {
        uint64_t m = 0;
        if (ReadMemoryRaw(task, cachedGf + 0x8, &m, 8) && ValidateMatchGame(m)) {
            g_matchGame.store(m);
            Log("[CACHE] hit em memoria validado gf=0x%llx mg=0x%llx\n",
                (unsigned long long)cachedGf, (unsigned long long)m);
            return m;
        }
        Log("[CACHE] miss, re-scan\n");
        g_gameFacade.store(0);
        g_matchGame.store(0);
    }

    uint64_t deadline = NowMs() + 45000ULL;

    uint64_t gfStr = FindStringAddressInMemory("GameFacade", deadline);
    if (!gfStr) { Log("[SCAN] GameFacade string nao encontrado\n"); return 0; }
    Log("[SCAN] GameFacade string @ 0x%llx\n", (unsigned long long)gfStr);

    uint64_t namePtrAddr = 0;
    if (!FindQwordInMemory(gfStr, deadline, namePtrAddr)) {
        Log("[SCAN] referencias online tier=heap ... candidatos=0\n");
        return 0;
    }
    Log("[SCAN] referencia @ 0x%llx\n", (unsigned long long)namePtrAddr);

    uint64_t classBase = 0, staticFields = 0;
    if (!ResolveGameFacadeFromNamePtr(namePtrAddr, classBase, staticFields)) {
        Log("[PROBE] stage=C (static_fields pointer nao legivel)\n");
        return 0;
    }

    uint64_t mg = 0;
    if (!ReadMemoryRaw(task, staticFields + 0x8, &mg, 8) || !ValidateMatchGame(mg)) {
        Log("[SCAN] MatchGame invalido apos GameFacade @ 0x%llx\n",
            (unsigned long long)staticFields);
        return 0;
    }

    g_gameFacade.store(staticFields);
    g_matchGame.store(mg);
    Log("[+] MatchGame validado: object=0x%llx gf=0x%llx\n",
        (unsigned long long)mg, (unsigned long long)staticFields);
    return mg;
}

bool RevalidateMatchGame() {
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    uint64_t cached = g_matchGame.load();
    if (cached && ValidateMatchGame(cached)) return true;

    uint64_t gf = g_gameFacade.load();
    if (gf) {
        uint64_t m = 0;
        if (ReadMemoryRaw(task, gf + 0x8, &m, 8) && ValidateMatchGame(m)) {
            g_matchGame.store(m);
            return true;
        }
        g_gameFacade.store(0);
        g_matchGame.store(0);
    }
    return false;
}

uint64_t GetCachedMatchGame()   { return g_matchGame.load(); }
uint64_t GetCachedGameFacade()  { return g_gameFacade.load(); }
uint64_t GetCachedUnityBase()   { return g_unityBase.load(); }
