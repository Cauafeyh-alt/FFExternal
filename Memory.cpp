// Memory.cpp — FFExternal V15.3.3
// mach_vm-backed tiered scanner + IL2CPP GameFacade resolver.
//
// Fixes vs V15.3.2:
//   - mach_vm_read_overwrite com mach_vm_size_t* (não vm_size_t*)
//   - mach_vm_region no walk (não vm_region_64) — o walk da V14 retornava
//     KERN_INVALID_ARGUMENT na primeira chamada e o log lia "0 candidatos"
//   - FindUnityBase via dyld_all_image_infos (não por scan de string)
//   - resolução de GameFacade via name ptr → Il2CppClass → static_fields
//     com probe de offsets plausíveis em vez de um único chute

#include "hack.hpp"

#include <mach/mach.h>
#include <mach/mach_vm.h>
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

// ---------------------------------------------------------------------------
// Globals (extern em hack.hpp — hack.cpp lê direto)
// ---------------------------------------------------------------------------

static task_t g_task = MACH_PORT_NULL;
static std::mutex g_taskMutex;

std::atomic<uint64_t> g_unityBase{0};
std::atomic<uint64_t> g_gameFacade{0};
std::atomic<uint64_t> g_matchGame{0};

// ---------------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------------

static FILE* g_logFile = nullptr;
static std::mutex g_logMutex;

void SetLogFile(FILE* f) {
    std::lock_guard<std::mutex> lk(g_logMutex);
    g_logFile = f;
}

static void Log(const char* fmt, ...) {
    std::lock_guard<std::mutex> lk(g_logMutex);
    FILE* f = g_logFile ? g_logFile : stderr;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fflush(f);
}

// ---------------------------------------------------------------------------
// Time
// ---------------------------------------------------------------------------

static inline uint64_t NowMs() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

// ---------------------------------------------------------------------------
// Task port
// ---------------------------------------------------------------------------

void SetTaskPort(task_t t) {
    std::lock_guard<std::mutex> lk(g_taskMutex);
    g_task = t;
}

task_t GetTaskPort() {
    std::lock_guard<std::mutex> lk(g_taskMutex);
    return g_task;
}

// ---------------------------------------------------------------------------
// Safe arithmetic — sanitizers para pointer math
// ---------------------------------------------------------------------------

uint64_t SafeAdd(uint64_t a, uint64_t b) {
    uint64_t r;
    if (__builtin_add_overflow(a, b, &r)) return 0;
    return r;
}

uint64_t SafeSub(uint64_t a, uint64_t b) {
    if (b > a) return 0;
    return a - b;
}

uint64_t SafeMul(uint64_t a, uint64_t b) {
    uint64_t r;
    if (__builtin_mul_overflow(a, b, &r)) return 0;
    return r;
}

// ---------------------------------------------------------------------------
// Raw memory access (mach_vm)
// ---------------------------------------------------------------------------

static bool ReadMemoryRaw(task_t task, uint64_t addr, void* buf, uint64_t size) {
    if (task == MACH_PORT_NULL || buf == nullptr || size == 0) return false;
    if (size > 0x40000000ULL) return false; // 1 GB cap per read
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        task,
        (mach_vm_address_t)addr,
        (mach_vm_size_t)size,
        (mach_vm_address_t)(uintptr_t)buf,
        &got);
    if (kr != KERN_SUCCESS) return false;
    return got == (mach_vm_size_t)size;
}

static bool WriteMemoryRaw(task_t task, uint64_t addr, const void* buf, uint64_t size) {
    if (task == MACH_PORT_NULL || buf == nullptr || size == 0) return false;
    if (size > 0x10000000ULL) return false; // 256 MB cap per write
    kern_return_t kr = mach_vm_write(
        task,
        (mach_vm_address_t)addr,
        (vm_offset_t)(uintptr_t)buf,
        (mach_msg_type_number_t)size);
    return kr == KERN_SUCCESS;
}

bool ReadMemory(uint64_t addr, void* buf, size_t size) {
    return ReadMemoryRaw(GetTaskPort(), addr, buf, (uint64_t)size);
}

bool WriteMemory(uint64_t addr, const void* buf, size_t size) {
    return WriteMemoryRaw(GetTaskPort(), addr, buf, (uint64_t)size);
}

// ---------------------------------------------------------------------------
// Region walk (mach_vm_region, 64-bit)
// ---------------------------------------------------------------------------

struct ReadableRange {
    uint64_t base;
    uint64_t size;
    int prot;
    bool readable;
    bool writable;
    bool executable;
};

static std::shared_ptr<const std::vector<ReadableRange>> g_ranges;
static uint64_t g_rangesTs = 0;
static std::mutex g_rangesMutex;

static void WalkRegions(task_t task, std::vector<ReadableRange>& out) {
    out.clear();
    if (task == MACH_PORT_NULL) return;

    mach_vm_address_t cursor = 0;
    for (;;) {
        mach_vm_address_t regionAddr = cursor;
        mach_vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;

        kern_return_t kr = mach_vm_region(
            task, &regionAddr, &regionSize,
            VM_REGION_BASIC_INFO_64,
            (vm_region_info_t)&info, &cnt, &obj);

        if (obj != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), obj);
        }
        if (kr != KERN_SUCCESS) break;      // KERN_INVALID_ADDRESS = fim da task
        if (regionSize == 0) break;

        ReadableRange r{};
        r.base = (uint64_t)regionAddr;
        r.size = (uint64_t)regionSize;
        r.prot = info.protection;
        r.readable = (info.protection & VM_PROT_READ) != 0;
        r.writable = (info.protection & VM_PROT_WRITE) != 0;
        r.executable = (info.protection & VM_PROT_EXECUTE) != 0;

        if (r.readable && r.size > 0) out.push_back(r);

        uint64_t next = SafeAdd((uint64_t)regionAddr, (uint64_t)regionSize);
        if (!next || next <= (uint64_t)regionAddr) break;
        cursor = (mach_vm_address_t)next;
    }
}

static std::shared_ptr<const std::vector<ReadableRange>> GetReadableRanges() {
    std::lock_guard<std::mutex> lk(g_rangesMutex);
    uint64_t now = NowMs();
    bool stale = !g_ranges || (now - g_rangesTs) > 30000;
    if (stale) {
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

// ---------------------------------------------------------------------------
// UnityBase via dyld_all_image_infos
// ---------------------------------------------------------------------------

static uint64_t FindUnityBaseFromDyld(task_t task) {
    struct task_dyld_info dyldInfo;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    kern_return_t kr = task_info(task, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    if (kr != KERN_SUCCESS) return 0;

    uint64_t allAddr = (uint64_t)dyldInfo.all_image_info_addr;
    if (!allAddr) return 0;

    // dyld_all_image_infos:
    //   +0x00 version (u32)
    //   +0x04 infoArrayCount (u32)
    //   +0x08 infoArray (ptr)
    // dyld_image_info (24 bytes):
    //   +0x00 imageLoadAddress (ptr)
    //   +0x08 imageFilePath    (ptr)
    //   +0x10 imageFileModDate (ptr)
    uint32_t infoArrayCount = 0;
    uint64_t infoArray = 0;
    if (!ReadMemoryRaw(task, allAddr + 0x4, &infoArrayCount, 4)) return 0;
    if (!ReadMemoryRaw(task, allAddr + 0x8, &infoArray, 8)) return 0;
    if (!infoArray || infoArrayCount == 0) return 0;
    if (infoArrayCount > 0x4000) infoArrayCount = 0x4000; // sanity

    uint64_t best = 0;
    for (uint32_t i = 0; i < infoArrayCount; ++i) {
        uint64_t imageAddr = 0;
        uint64_t pathPtr = 0;
        uint64_t entry = infoArray + (uint64_t)i * 24;
        if (!ReadMemoryRaw(task, entry + 0, &imageAddr, 8)) continue;
        if (!ReadMemoryRaw(task, entry + 8, &pathPtr, 8)) continue;
        if (!imageAddr || !pathPtr) continue;

        char path[512];
        memset(path, 0, sizeof(path));
        if (!ReadMemoryRaw(task, pathPtr, path, sizeof(path) - 1)) continue;

        if (strstr(path, "UnityFramework") != nullptr) {
            if (!best || imageAddr < best) best = imageAddr;
        }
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
    Log("[+] UnityFramework identificado: base=0x%llx\n", (unsigned long long)base);
    outBase = base;
    return true;
}

// ---------------------------------------------------------------------------
// String scan (tier 0) — readonly first, depois writable
// ---------------------------------------------------------------------------

static uint64_t FindStringAddressInMemory(const char* needle, uint64_t deadlineMs) {
    if (!needle || !*needle) return 0;
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return 0;

    auto ranges = GetReadableRanges();
    if (!ranges || ranges->empty()) return 0;

    std::vector<ReadableRange> ordered;
    ordered.reserve(ranges->size());
    for (const auto& r : *ranges) if (!r.writable) ordered.push_back(r);
    for (const auto& r : *ranges) if (r.writable)  ordered.push_back(r);

    const size_t CHUNK = 4 * 1024 * 1024;
    std::vector<uint8_t> buf(CHUNK);
    const size_t nl = strlen(needle);

    for (const auto& r : ordered) {
        if (NowMs() > deadlineMs) return 0;
        if (r.size < nl) continue;
        if (r.size > 0x40000000ULL) continue; // skip shared cache (>=1 GB)

        uint64_t off = 0;
        while (off < r.size) {
            if (NowMs() > deadlineMs) return 0;
            size_t toRead = (size_t)std::min<uint64_t>(CHUNK, r.size - off);
            if (toRead == 0) break;

            if (!ReadMemoryRaw(task, r.base + off, buf.data(), toRead)) {
                off += toRead;
                continue;
            }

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

// ---------------------------------------------------------------------------
// Qword scan — writable first (Il2CppClass structs vivem no heap)
// ---------------------------------------------------------------------------

static bool FindQwordInMemory(uint64_t target, uint64_t deadlineMs, uint64_t& outAddr) {
    outAddr = 0;
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    auto ranges = GetReadableRanges();
    if (!ranges || ranges->empty()) return false;

    std::vector<ReadableRange> ordered;
    ordered.reserve(ranges->size());
    for (const auto& r : *ranges) if (r.writable)  ordered.push_back(r);
    for (const auto& r : *ranges) if (!r.writable) ordered.push_back(r);

    const size_t CHUNK = 8 * 1024 * 1024;
    std::vector<uint64_t> qbuf(CHUNK / 8);

    for (const auto& r : ordered) {
        if (NowMs() > deadlineMs) return false;
        if (r.size < 8) continue;
        if (r.size > 0x40000000ULL) continue;

        uint64_t off = 0;
        while (off < r.size) {
            if (NowMs() > deadlineMs) return false;

            uint64_t abs = r.base + off;
            if ((abs & 7ULL) != 0) {
                off += (8 - (abs & 7ULL));
                continue;
            }

            uint64_t remain = r.size - off;
            size_t toRead = (size_t)std::min<uint64_t>(CHUNK, remain);
            toRead &= ~(size_t)7;
            if (toRead < 8) break;

            if (!ReadMemoryRaw(task, abs, qbuf.data(), toRead)) {
                off += toRead;
                continue;
            }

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

// ---------------------------------------------------------------------------
// IL2CPP GameFacade resolution
// ---------------------------------------------------------------------------

static bool ValidateMatchGame(uint64_t mg) {
    if (!mg) return false;
    if (mg < 0x100000000ULL) return false;
    uint64_t m = 0;
    if (!ReadMemory(mg + 0x90, &m, 8)) return false; // MatchGame.m_Match
    if (!m) return false;
    if (m < 0x100000000ULL) return false;
    return true;
}

// namePtrAddr = endereço do qword que aponta pra string "GameFacade".
// Esse qword é o campo `name` do Il2CppClass struct.
//   classBase    = namePtrAddr - nameOffset
//   staticFields = *(classBase + staticFieldsOffset)  → bloco GameFacade
static bool ResolveGameFacadeFromNamePtr(uint64_t namePtrAddr,
                                          uint64_t& classBase,
                                          uint64_t& staticFields) {
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) return false;

    // Il2CppClass.name geralmente em 0x10 ou 0x18 (varia por versão)
    static const uint64_t nameOffsets[] = { 0x10, 0x18, 0x08, 0x20 };
    // Il2CppClass.static_fields — janela ampla, validada por leitura real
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
            if (!ReadMemoryRaw(task, sfAddr, &sf, 8)) continue;
            if (!sf || sf < 0x100000000ULL) continue;

            // static_fields block: [0x0]=CurrentGame, [0x8]=CurrentMatchGame
            uint64_t curGame = 0;
            uint64_t curMatch = 0;
            if (!ReadMemoryRaw(task, sf + 0x0, &curGame, 8)) continue;
            if (!ReadMemoryRaw(task, sf + 0x8, &curMatch, 8)) continue;
            if (!curMatch) continue;
            if (!ValidateMatchGame(curMatch)) continue;

            classBase = cb;
            staticFields = sf;
            return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Public: FindStaticMatchGame
// ---------------------------------------------------------------------------

uint64_t FindStaticMatchGame() {
    task_t task = GetTaskPort();
    if (task == MACH_PORT_NULL) {
        Log("[-] FindStaticMatchGame: task port indisponivel\n");
        return 0;
    }

    // runtime cache revalidation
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

    uint64_t deadline = NowMs() + 45000ULL; // fatia de 45s por chamada

    // step 1: localizar a string "GameFacade" em memória
    uint64_t gfStr = FindStringAddressInMemory("GameFacade", deadline);
    if (!gfStr) {
        Log("[SCAN] GameFacade string nao encontrado (deadline)\n");
        return 0;
    }
    Log("[SCAN] GameFacade string @ 0x%llx\n", (unsigned long long)gfStr);

    // step 2: localizar o qword que aponta pra essa string
    uint64_t namePtrAddr = 0;
    if (!FindQwordInMemory(gfStr, deadline, namePtrAddr)) {
        Log("[SCAN] referencias online tier=heap ... candidatos=0\n");
        return 0;
    }
    Log("[SCAN] referencia @ 0x%llx\n", (unsigned long long)namePtrAddr);

    // step 3: resolver Il2CppClass e static_fields
    uint64_t classBase = 0;
    uint64_t staticFields = 0;
    if (!ResolveGameFacadeFromNamePtr(namePtrAddr, classBase, staticFields)) {
        Log("[PROBE] ... stage=C (static_fields pointer nao legivel)\n");
        return 0;
    }

    // step 4: ler GameFacade.CurrentMatchGame
    uint64_t mg = 0;
    if (!ReadMemoryRaw(task, staticFields + 0x8, &mg, 8) || !ValidateMatchGame(mg)) {
        Log("[SCAN] MatchGame invalido apos GameFacade @ 0x%llx\n",
            (unsigned long long)staticFields);
        return 0;
    }

    g_gameFacade.store(staticFields);
    g_matchGame.store(mg);
    Log("[+] MatchGame validado online: object=0x%llx gf=0x%llx\n",
        (unsigned long long)mg, (unsigned long long)staticFields);
    return mg;
}

// ---------------------------------------------------------------------------
// Public: revalidation helpers (usado por hack.cpp no loop 500ms)
// ---------------------------------------------------------------------------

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

uint64_t GetCachedMatchGame()  { return g_matchGame.load(); }
uint64_t GetCachedGameFacade() { return g_gameFacade.load(); }
uint64_t GetCachedUnityBase()  { return g_unityBase.load(); }
