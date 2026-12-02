#include "GameReader.hpp"
#include "offset.hpp"
#include "mach_vm_shim.h"

#include <mach/mach.h>
#include <mach/vm_region.h>
#include <mach-o/dyld_images.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <chrono>
#include <thread>
#include <mutex>
#include <memory>
#include <algorithm>

extern "C" void oll_screen_size(float& w, float& h);

namespace oll {

typedef uint64_t u64;
typedef uint32_t u32;

// Il2CppArray layout on ARM64:
//   +0x00  klass*        (8)
//   +0x08  monitor*      (8)
//   +0x10  bounds*       (8)
//   +0x18  max_length    (8)
//   +0x20  elements[0]
// List<T>._items points at the array header, so elements start at
// _items + 0x20, NOT at _items.
static constexpr u64 kIl2CppArrayHeaderSize = 0x20;

// AVISO: 0 desabilita leitura de nome.
static constexpr u64 kPlayerNameOff = 0;

// Offsets alternativos de HP, testados em ordem se o principal falhar.
// O principal é Player_TeamModeID + 4. Se devolver <0, >100 ou NaN,
// tenta os candidatos.
static const u64 kHealthFallbackOffsets[] = {
    0x4A8ULL, 0x4ACULL, 0x4B0ULL, 0x440ULL, 0x438ULL,
};

struct PlayerRow {
    u64 address;
    u64 transform;
    float x, y, z;
    float pitch, yaw;
    float health;
    int   team;
    bool  is_bot;
    bool  have_transform;
    char  name[32];
};

static task_t g_task = MACH_PORT_NULL;
static std::mutex g_taskMu;
static pid_t  g_pid  = -1;

// Log only once per process when we detect rotation format.
static std::atomic<bool> g_rotation_logged{false};

static u64 SafeAdd(u64 a, u64 b) { u64 r; return __builtin_add_overflow(a,b,&r)?0:r; }

static void grLog(const char* msg) {
    FILE* f = fopen("/var/mobile/onInject.log", "a");
    if (f) { fprintf(f, "[GameReader] %s\n", msg); fflush(f); fclose(f); }
}

static bool ReadRaw(task_t t, u64 addr, void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x40000000ULL) return false;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(t, (mach_vm_address_t)addr,
                                  (mach_vm_size_t)sz,
                                  (mach_vm_address_t)(uintptr_t)buf,
                                  &got) == KERN_SUCCESS
        && got == (mach_vm_size_t)sz;
}
static bool WriteRaw(task_t t, u64 addr, const void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x10000000ULL) return false;
    return mach_vm_write(t, (mach_vm_address_t)addr,
                         (vm_offset_t)(uintptr_t)buf,
                         (mach_msg_type_number_t)sz) == KERN_SUCCESS;
}
static bool Rd(task_t t, u64 a, void* b, size_t s) { return ReadRaw(t,a,b,s); }
static bool Wr(task_t t, u64 a, const void* b, size_t s) { return WriteRaw(t,a,b,s); }

static bool ReadCString(task_t t, u64 addr, char* out, size_t cap) {
    if (!addr || addr < 0x100000000ULL || cap < 2) return false;
    out[0] = 0;
    size_t want = cap - 1;
    if (!Rd(t, addr, out, want)) return false;
    out[want] = 0;
    size_t n = strnlen(out, want);
    if (n < 2 || n > 24) return false;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)out[i];
        if (c < 0x20 || c == 0x7F) return false;
    }
    return true;
}

static pid_t FindFreeFirePID() {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc*)malloc(size);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) { free(procs); return -1; }
    size_t n = size / sizeof(struct kinfo_proc);
    pid_t pid = -1;
    for (size_t i = 0; i < n; ++i) {
        const char* nm = procs[i].kp_proc.p_comm;
        if (strstr(nm, "FreeFire") || strstr(nm, "freefire") ||
            strstr(nm, "Garena")   || strstr(nm, "garena")) { pid = procs[i].kp_proc.p_pid; break; }
    }
    free(procs);
    return pid;
}

static task_t T() {
    std::lock_guard<std::mutex> lk(g_taskMu);
    if (g_task == MACH_PORT_NULL) return MACH_PORT_NULL;
    if (mach_port_mod_refs(mach_task_self(), g_task, MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) {
        return MACH_PORT_NULL;
    }
    return g_task;
}

static void ReleaseTask(task_t t) {
    if (t != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), t);
    }
}

static void InvalidateTask() {
    std::lock_guard<std::mutex> lk(g_taskMu);
    if (g_task != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), g_task);
        g_task = MACH_PORT_NULL;
    }
    g_pid = -1;
}

static bool AttachTask() {
    std::lock_guard<std::mutex> lk(g_taskMu);

    if (g_task != MACH_PORT_NULL) {
        struct task_basic_info info;
        mach_msg_type_number_t info_count = TASK_BASIC_INFO_COUNT;
        kern_return_t kr = task_info(g_task, TASK_BASIC_INFO,
                                     (task_info_t)&info, &info_count);
        if (kr == KERN_SUCCESS) return true;

        mach_port_deallocate(mach_task_self(), g_task);
        g_task = MACH_PORT_NULL;
        g_pid = -1;
    }

    pid_t pid = FindFreeFirePID();
    if (pid < 0) return false;
    task_t t = MACH_PORT_NULL;
    if (task_for_pid(mach_task_self(), pid, &t) != KERN_SUCCESS || t == MACH_PORT_NULL) return false;
    g_task = t;
    g_pid  = pid;
    return true;
}

struct Range { u64 base, size; };

static std::vector<Range> Regions(task_t t) {
    std::vector<Range> out;
    mach_vm_address_t cur = 0;
    for (;;) {
        mach_vm_address_t a = cur;
        mach_vm_size_t sz = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        if (mach_vm_region(t, &a, &sz, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (sz == 0) break;
        if (info.protection & VM_PROT_READ) out.push_back({(u64)a,(u64)sz});
        u64 next = SafeAdd((u64)a, (u64)sz);
        if (!next || next <= (u64)a) break;
        cur = (mach_vm_address_t)next;
    }
    return out;
}

static u64 FindString(task_t t, const char* needle, u64 deadlineMs, const std::vector<Range>& ranges) {
    if (!needle || !*needle) return 0;
    size_t nl = strlen(needle);
    const size_t CHUNK = 4*1024*1024;
    std::vector<uint8_t> buf(CHUNK);
    auto now = [](){ return (u64)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count(); };
    for (const auto& r : ranges) {
        if (now() > deadlineMs) return 0;
        if (r.size < nl || r.size > 0x40000000ULL) continue;
        u64 off = 0;
        while (off < r.size) {
            if (now() > deadlineMs) return 0;
            size_t toRead = (size_t)std::min<u64>(CHUNK, r.size - off);
            if (!toRead) break;
            if (!ReadRaw(t, r.base+off, buf.data(), toRead)) { off += toRead; continue; }
            if (toRead >= nl) {
                const uint8_t* end = buf.data() + (toRead - nl);
                const uint8_t* p = buf.data();
                while (p <= end) {
                    const void* hit = memchr(p, (uint8_t)needle[0], (size_t)(end-p)+1);
                    if (!hit) break;
                    const uint8_t* hp = (const uint8_t*)hit;
                    if (memcmp(hp, needle, nl) == 0) return r.base + off + (u64)(hp - buf.data());
                    p = hp + 1;
                }
            }
            off += toRead;
        }
    }
    return 0;
}

static bool FindQword(task_t t, u64 val, u64 deadlineMs, const std::vector<Range>& ranges, u64& out) {
    out = 0;
    const size_t CHUNK = 8*1024*1024;
    std::vector<u64> qbuf(CHUNK/8);
    auto now = [](){ return (u64)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count(); };
    for (const auto& r : ranges) {
        if (now() > deadlineMs) return false;
        if (r.size < 8 || r.size > 0x40000000ULL) continue;
        u64 off = 0;
        while (off < r.size) {
            if (now() > deadlineMs) return false;
            u64 abs = r.base + off;
            if (abs & 7ULL) { off += (8 - (abs & 7ULL)); continue; }
            u64 remain = r.size - off;
            size_t toRead = (size_t)std::min<u64>(CHUNK, remain) & ~(size_t)7;
            if (toRead < 8) break;
            if (!ReadRaw(t, abs, qbuf.data(), toRead)) { off += toRead; continue; }
            size_t nq = toRead / 8;
            for (size_t i = 0; i < nq; ++i) if (qbuf[i] == val) { out = abs + (u64)i*8; return true; }
            off += toRead;
        }
    }
    return false;
}

static bool ValidateMG(task_t t, u64 mg) {
    if (!mg || mg < 0x100000000ULL) return false;
    u64 m = 0;
    return Rd(t, mg + 0x90, &m, 8) && m > 0x100000000ULL;
}

static bool ResolveGF(task_t t, u64 namePtr, u64& classBase, u64& staticFields) {
    static const u64 nameOffs[]  = { 0x10, 0x18, 0x08, 0x20 };
    static const u64 sfOffs[]    = { 0xB8,0xB0,0xC0,0xA8,0xC8,0xD0,0xD8,0xE0,0xE8,0x08,0x10,0x18,0x20 };
    for (u64 no : nameOffs) {
        if (namePtr < no) continue;
        u64 cb = namePtr - no;
        for (u64 so : sfOffs) {
            u64 sfAddr = SafeAdd(cb, so);
            u64 sf = 0;
            if (!Rd(t, sfAddr, &sf, 8) || sf < 0x100000000ULL) continue;
            u64 curGame = 0, curMatch = 0;
            if (!Rd(t, sf+0x0, &curGame, 8)) continue;
            if (!Rd(t, sf+0x8, &curMatch, 8)) continue;
            if (!curMatch || !ValidateMG(t, curMatch)) continue;
            classBase = cb; staticFields = sf; return true;
        }
    }
    return false;
}

static u64 ResolveMatchGame(task_t t, u64& gfOut) {
    gfOut = 0;
    auto ranges = Regions(t);
    if (ranges.empty()) return 0;
    u64 deadline = (u64)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count() + 45000ULL;

    u64 gfStr = FindString(t, "GameFacade", deadline, ranges);
    if (!gfStr) return 0;

    u64 namePtr = 0;
    if (!FindQword(t, gfStr, deadline, ranges, namePtr)) return 0;

    u64 cb = 0, sf = 0;
    if (!ResolveGF(t, namePtr, cb, sf)) return 0;

    u64 mg = 0;
    if (!Rd(t, sf+0x8, &mg, 8) || !ValidateMG(t, mg)) return 0;
    gfOut = sf;
    return mg;
}

// Il2CppArray: elementos em data + 0x20. O _items aponta pro header,
// não pro primeiro elemento.
static bool LooksLikeList(task_t t, u64 listAddr, u64& firstOut, u32& countOut) {
    firstOut = 0; countOut = 0;
    if (!listAddr || listAddr < 0x100000000ULL) return false;
    u64 data = 0;
    u32 cnt  = 0;
    if (!Rd(t, listAddr + Offsets::List_Data,  &data, 8) || !data) return false;
    if (!Rd(t, listAddr + Offsets::List_Count, &cnt,  4)) return false;
    if (cnt < 1 || cnt > 512) return false;
    if (data < 0x100000000ULL) return false;

    // Primeiro elemento em data + 0x20.
    u64 first = 0;
    if (!Rd(t, data + kIl2CppArrayHeaderSize, &first, 8)) return false;
    if (first < 0x100000000ULL) return false;
    int32_t bot = -1;
    if (!Rd(t, first + Offsets::Player_IsClientBot, &bot, 4)) return false;
    if (bot != 0 && bot != 1) return false;
    firstOut = first; countOut = cnt; return true;
}

static u64 FindListFromMG(task_t t, u64 mg) {
    if (!mg) return 0;
    for (u64 off = Offsets::JM_Candidate_Min; off <= Offsets::JM_Candidate_Max; off += Offsets::JM_Candidate_Step) {
        u64 cand = 0;
        if (!Rd(t, mg + off, &cand, 8) || cand < 0x100000000ULL) continue;
        for (u64 lo : { (u64)Offsets::JM_PlayerList, (u64)Offsets::JM_PlayerList2 }) {
            u64 listAddr = 0;
            if (!Rd(t, cand + lo, &listAddr, 8) || !listAddr) continue;
            u64 first = 0; u32 cnt = 0;
            if (LooksLikeList(t, listAddr, first, cnt)) return listAddr;
        }
    }
    return 0;
}

static bool ReadVec3(task_t t, u64 addr, float& x, float& y, float& z) {
    float v[3];
    if (!Rd(t, addr, v, sizeof(v))) return false;
    x = v[0]; y = v[1]; z = v[2]; return true;
}

// ReadRotation — detecta quaternion vs Euler em runtime.
// Unity Transform.rotation é Quaternion (x,y,z,w). Alguns alvos
// (inclusive patches do FreeFire) expõem eulerAngles ou um proxy.
//
// Heurística: magnitude de 4 floats em [0.9, 1.1] + cada componente
// em [-1.01, 1.01] = quaternion. Caso contrário, trata como (pitch, yaw, roll).
//
// isQuatOut: se não-nulo, recebe 1 se foi interpretado como quaternion.
static bool ReadRotation(task_t t, u64 addr, float& pitch, float& yaw, int* isQuatOut) {
    float v[4];
    if (!Rd(t, addr, v, sizeof(v))) return false;

    float mag = v[0]*v[0] + v[1]*v[1] + v[2]*v[2] + v[3]*v[3];
    bool looksQuat = (mag > 0.9f && mag < 1.1f)
                  && fabsf(v[0]) <= 1.01f && fabsf(v[1]) <= 1.01f
                  && fabsf(v[2]) <= 1.01f && fabsf(v[3]) <= 1.01f
                  && mag > 0.0f;

    if (looksQuat) {
        // Unity: (x, y, z, w). Ordem armazenada = x,y,z,w.
        float x = v[0], y = v[1], z = v[2], w = v[3];
        // Normaliza (por segurança)
        float inv = 1.0f / sqrtf(mag);
        x *= inv; y *= inv; z *= inv; w *= inv;

        const float R2D = 57.2957795f;
        // Pitch (rotação em X) = asin(-2(yz - wx))
        float sinp = -2.0f * (y*z - w*x);
        if (sinp >  1.0f) sinp =  1.0f;
        if (sinp < -1.0f) sinp = -1.0f;
        pitch = asinf(sinp) * R2D;
        // Yaw (rotação em Y) = atan2(2(wy + xz), 1 - 2(x² + y²))
        yaw   = atan2f(2.0f * (w*y + x*z), 1.0f - 2.0f*(x*x + y*y)) * R2D;

        if (isQuatOut) *isQuatOut = 1;
        return true;
    }

    // Euler: (pitch, yaw, roll) como antes.
    pitch = v[0];
    yaw   = v[1];
    if (isQuatOut) *isQuatOut = 0;
    return true;
}

static bool ReadHealth(task_t t, u64 playerAddr, float& hpOut) {
    // Primário: Player_TeamModeID + 4 (chute do offset.hpp)
    float hp = -1.0f;
    if (Rd(t, playerAddr + Offsets::Player_TeamModeID + 4, &hp, 4)) {
        if (hp >= 0.0f && hp <= 100.0f && !std::isnan(hp)) {
            hpOut = hp;
            return true;
        }
    }
    // Fallback: tenta offsets alternativos. Para no primeiro [0..100] válido.
    for (u64 alt : kHealthFallbackOffsets) {
        float cand = -1.0f;
        if (!Rd(t, playerAddr + alt, &cand, 4)) continue;
        if (cand >= 0.0f && cand <= 100.0f && !std::isnan(cand)) {
            hpOut = cand;
            return true;
        }
    }
    hpOut = -1.0f;
    return false;
}

static int WalkPlayers(task_t t, u64 mg, u64& localOut, std::vector<PlayerRow>& out) {
    localOut = 0;
    out.clear();
    u64 listAddr = FindListFromMG(t, mg);
    if (!listAddr) return 0;
    u64 data = 0;
    u32 cnt  = 0;
    if (!Rd(t, listAddr + Offsets::List_Data,  &data, 8) || !data) return 0;
    if (!Rd(t, listAddr + Offsets::List_Count, &cnt,  4)) return 0;
    if (cnt < 1 || cnt > 512) return 0;
    out.reserve((size_t)cnt);

    // Para log de formato de rotação, decidido no primeiro player válido.
    int lastIsQuat = -1;

    for (u32 i = 0; i < cnt; ++i) {
        u64 p = 0;
        // Elementos em data + 0x20 + i*8, não data + i*8.
        if (!Rd(t, data + kIl2CppArrayHeaderSize + (u64)i*8, &p, 8) || !p) continue;
        if (p < 0x100000000ULL) continue;

        PlayerRow pr{};
        pr.address = p;

        u64 tr = 0;
        if (!Rd(t, p + Offsets::Player_MainCameraTransform, &tr, 8) || !tr) {
            // Sem transform, player não serve pra ESP. Pula.
            continue;
        }
        pr.transform = tr;

        // Leitura de posição — checa o retorno.
        if (!ReadVec3(t, tr + Offsets::Transform_Position, pr.x, pr.y, pr.z)) {
            continue;
        }
        // Leitura de rotação — detecta quaternion vs Euler.
        int isQuat = -1;
        if (!ReadRotation(t, tr + Offsets::Transform_Rotation, pr.pitch, pr.yaw, &isQuat)) {
            continue;
        }
        lastIsQuat = isQuat;
        pr.have_transform = true;

        int32_t team = 0, bot = 0;
        if (Rd(t, p + Offsets::Player_TeamModeID, &team, 4)) pr.team = team;
        if (Rd(t, p + Offsets::Player_IsClientBot, &bot,  4)) pr.is_bot = (bot != 0);

        // HP com fallback interno.
        ReadHealth(t, p, pr.health);

        if (kPlayerNameOff) {
            u64 namePtr = 0;
            if (Rd(t, p + kPlayerNameOff, &namePtr, 8)) {
                ReadCString(t, namePtr, pr.name, sizeof(pr.name));
            }
        }
        out.push_back(pr);
    }

    // Log once per process se detectou quaternion.
    if (lastIsQuat >= 0 && !g_rotation_logged.load(std::memory_order_relaxed)) {
        if (g_rotation_logged.exchange(true, std::memory_order_relaxed) == false) {
            char buf[128];
            snprintf(buf, sizeof(buf), "rotation format = %s",
                     lastIsQuat ? "QUATERNION (convertido para Euler)" : "EULER (usado direto)");
            grLog(buf);
        }
    }

    bool foundLocal = false;
    for (const auto& p : out) {
        if (p.is_bot || !p.have_transform || p.health <= 0.0f) continue;
        float aim[2] = {0.0f, 0.0f};
        if (Rd(t, p.address + Offsets::Player_CurrentAimRotation, aim, sizeof(aim))) {
            if (!std::isnan(aim[0]) && !std::isnan(aim[1]) &&
                !(aim[0] == 0.0f && aim[1] == 0.0f)) {
                localOut = p.address;
                foundLocal = true;
                break;
            }
        }
    }
    if (!foundLocal) {
        for (const auto& p : out) {
            if (!p.is_bot && p.have_transform && p.health > 0.0f) { localOut = p.address; break; }
        }
    }
    return (int)out.size();
}

static void VecToAngles(float dx, float dy, float dz, float& pitch, float& yaw) {
    const float R2D = 57.2957795f;
    float horiz = sqrtf(dx*dx + dz*dz);
    yaw   = atan2f(dx, dz)  * R2D;
    pitch = atan2f(-dy, horiz) * R2D;
}

static inline float NormalizeDelta180(float d) {
    while (d >  180.0f) d -= 360.0f;
    while (d < -180.0f) d += 360.0f;
    return d;
}
static float AngleDist(float p1, float y1, float p2, float y2) {
    float dp = NormalizeDelta180(p1 - p2);
    float dy = NormalizeDelta180(y1 - y2);
    return sqrtf(dp*dp + dy*dy);
}

static bool W2S(float wx, float wy, float wz,
                float cx, float cy, float cz, float pitch, float yaw,
                float sw, float sh, float& ox, float& oy) {
    const float PI = 3.14159265f;
    float yr = yaw * PI / 180.0f;
    float pr = pitch * PI / 180.0f;
    float dx = wx - cx, dy = wy - cy, dz = wz - cz;
    float cyaw = cosf(yr), syaw = sinf(yr);
    float cp   = cosf(pr), sp   = sinf(pr);
    float x1 =  cyaw*dx + syaw*dz;
    float z1 = -syaw*dx + cyaw*dz;
    float y2 =  cp*dy - sp*z1;
    float z2 =  sp*dy + cp*z1;
    if (z2 <= 0.1f) return false;
    const float FOV_Y = 60.0f * PI / 180.0f;
    float focal = (sh * 0.5f) / tanf(FOV_Y * 0.5f);
    ox = sw * 0.5f + (x1 / z2) * focal;
    oy = sh * 0.5f - (y2 / z2) * focal;
    return true;
}

GameReader& GameReader::Instance() { static GameReader g; return g; }

GameReader::~GameReader() {
    Stop();
    InvalidateTask();
}

void GameReader::SetConfig(const FFConfig& c) { std::lock_guard<std::mutex> lk(mu_); cfg_ = c; }
FFConfig GameReader::GetConfig() const { std::lock_guard<std::mutex> lk(mu_); return cfg_; }
std::vector<FFEntity> GameReader::GetSnapshot() const { std::lock_guard<std::mutex> lk(mu_); return entities_; }
uint64_t GameReader::MatchGameAddr() const { return mg_.load(); }
int      GameReader::PlayerCount()  const { return count_.load(); }
bool     GameReader::HaveTaskPort() const { return taskOk_.load(); }

void GameReader::Start() {
    if (running_.exchange(true)) return;
    loopThread_ = std::thread([this]{ LoopThread(); });
    aimbotThread_ = std::thread([this]{ AimbotThread(); });
}

void GameReader::Stop() {
    running_.store(false);
    if (loopThread_.joinable()) loopThread_.join();
    if (aimbotThread_.joinable()) aimbotThread_.join();
}

void GameReader::LoopThread() {
    float screenW = 0, screenH = 0;
    int failStreak = 0;

    while (running_.load()) {
        task_t t = T();
        if (!t) {
            taskOk_.store(false);
            {
                std::lock_guard<std::mutex> lk(mu_);
                entities_.clear();
                count_.store(0);
            }
            AttachTask();
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
            continue;
        }
        taskOk_.store(true);

        u64 mg = mg_.load();
        if (!mg || !ValidateMG(t, mg)) {
            u64 gf = 0;
            mg = ResolveMatchGame(t, gf);
            mg_.store(mg); gf_.store(gf);
            if (!mg) {
                if (++failStreak > 60) {
                    taskOk_.store(false);
                    InvalidateTask();
                    failStreak = 0;
                    AttachTask();
                    std::lock_guard<std::mutex> lk(mu_);
                    entities_.clear();
                    count_.store(0);
                }
            } else {
                failStreak = 0;
            }
        }

        if (mg) {
            u64 local = 0;
            std::vector<PlayerRow> rows;
            int n = WalkPlayers(t, mg, local, rows);
            local_.store(local);
            count_.store(n);

            oll_screen_size(screenW, screenH);
            if (screenW < 1 || screenH < 1) { screenW = 390; screenH = 844; }

            std::vector<FFEntity> ents;
            const PlayerRow* localRow = nullptr;
            for (const auto& r : rows) {
                if (r.address == local) { localRow = &r; break; }
            }

            for (const auto& r : rows) {
                if (r.address == local) continue;
                if (r.health <= 0.0f) continue;
                if (!r.have_transform) continue;
                FFEntity e{};
                e.address = r.address;
                e.health  = r.health;
                e.team    = r.team;
                float fx, fy, hx, hy;
                bool fok = localRow && W2S(r.x, r.y,                    r.z, localRow->x, localRow->y, localRow->z,
                                           localRow->pitch, localRow->yaw, screenW, screenH, fx, fy);
                bool hok = localRow && W2S(r.x, r.y + 1.6f, r.z, localRow->x, localRow->y, localRow->z,
                                           localRow->pitch, localRow->yaw, screenW, screenH, hx, hy);
                if (!fok || !hok) continue;
                if (hx < -100 || hx > screenW + 100) continue;
                if (fy < -100 || hy > screenH + 100) continue;
                e.screen_x = fx; e.screen_y = fy;
                e.head_x = hx;   e.head_y = hy;
                e.visible = true;
                if (localRow) {
                    float dx = r.x - localRow->x, dy = r.y - localRow->y, dz = r.z - localRow->z;
                    e.distance = sqrtf(dx*dx + dy*dy + dz*dz);
                } else e.distance = -1.0f;

                if (r.name[0]) {
                    strncpy(e.name, r.name, sizeof(e.name) - 1);
                    e.name[sizeof(e.name) - 1] = 0;
                } else {
                    e.name[0] = 0;
                }
                ents.push_back(e);
            }

            std::lock_guard<std::mutex> lk(mu_);
            entities_ = std::move(ents);
        } else {
            std::lock_guard<std::mutex> lk(mu_);
            entities_.clear();
            count_.store(0);
        }

        ReleaseTask(t);
        std::this_thread::sleep_for(std::chrono::milliseconds(16));
    }
}

void GameReader::AimbotThread() {
    while (running_.load()) {
        task_t t = T();
        if (!t) { std::this_thread::sleep_for(std::chrono::milliseconds(200)); continue; }
        FFConfig cfg = GetConfig();
        u64 local = local_.load();
        if (!cfg.aimbot || !local) {
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            continue;
        }

        u64 mg = mg_.load();
        if (!mg) {
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
            continue;
        }

        u64 localOut = 0;
        std::vector<PlayerRow> rows;
        if (WalkPlayers(t, mg, localOut, rows) <= 0) {
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
            continue;
        }
        if (localOut != local) {
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
            continue;
        }

        const PlayerRow* lp = nullptr;
        for (const auto& r : rows) if (r.address == local) { lp = &r; break; }
        if (!lp || !lp->have_transform) {
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            continue;
        }

        float bestAng = cfg.aimbot_fov;
        u64 bestP = 0;
        float bestPitch = 0, bestYaw = 0;

        for (const auto& r : rows) {
            if (r.address == local) continue;
            if (r.is_bot) continue;
            if (r.team == lp->team) continue;
            if (r.health <= 0.0f) continue;
            if (!r.have_transform) continue;
            float dx = r.x - lp->x;
            float dy = (r.y + 1.5f) - lp->y;
            float dz = r.z - lp->z;
            float tp, ty;
            VecToAngles(dx, dy, dz, tp, ty);
            float ad = AngleDist(lp->pitch, lp->yaw, tp, ty);
            if (ad < bestAng) { bestAng = ad; bestP = r.address; bestPitch = tp; bestYaw = ty; }
        }
        if (bestP) {
            u64 aimAddr = local + Offsets::Player_CurrentAimRotation;
            float cur[2] = { lp->pitch, lp->yaw };
            Rd(t, aimAddr, cur, sizeof(cur));
            float s = cfg.aimbot_smooth < 1.0f ? 1.0f : cfg.aimbot_smooth;
            float np = NormalizeDelta180(NormalizeDelta180(bestPitch - cur[0]) / s + cur[0]);
            float ny = NormalizeDelta180(NormalizeDelta180(bestYaw   - cur[1]) / s + cur[1]);
            float out[2] = { np, ny };
            Wr(t, aimAddr, out, sizeof(out));
        }
        ReleaseTask(t);
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
}

} // namespace oll