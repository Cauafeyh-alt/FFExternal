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
#include <unordered_map>
#include <stdlib.h>
#include <vector>

extern "C" void oll_screen_size(float& w, float& h);

namespace oll {
typedef uint64_t u64;
typedef uint32_t u32;
typedef int32_t  i32;

// ============================================================================
// Matematica (Vector3 / Quaternion no layout do Unity: x,y,z,w)
// ============================================================================
struct Vec3 { float x, y, z; };
struct Quat { float x, y, z, w; };

static Quat QuatNorm(Quat q) {
    float m = sqrtf(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    if (m < 1e-6f) return {0, 0, 0, 1};
    float inv = 1.0f / m;
    return { q.x*inv, q.y*inv, q.z*inv, q.w*inv };
}
// q = a * b (ordem do Unity: aplicar b primeiro, depois a)
static Quat QuatMul(const Quat& a, const Quat& b) {
    return {
        a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
        a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
        a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
        a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z
    };
}
static Vec3 QuatRotate(const Quat& qIn, const Vec3& v) {
    Quat q = QuatNorm(qIn);
    Vec3 u = { q.x, q.y, q.z };
    float s = q.w;
    Vec3 t = { 2.0f*(u.y*v.z - u.z*v.y),
               2.0f*(u.z*v.x - u.x*v.z),
               2.0f*(u.x*v.y - u.y*v.x) };
    return { v.x + s*t.x + (u.y*t.z - u.z*t.y),
             v.y + s*t.y + (u.z*t.x - u.x*t.z),
             v.z + s*t.z + (u.x*t.y - u.y*t.x) };
}
static Quat QuatSlerp(Quat a, Quat b, float t) {
    if (t <= 0.0f) return a;
    if (t >= 1.0f) return b;
    float d = a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w;
    if (d < 0.0f) { b.x=-b.x; b.y=-b.y; b.z=-b.z; b.w=-b.w; d=-d; }
    if (d > 0.9995f) {
        return QuatNorm({ a.x+(b.x-a.x)*t, a.y+(b.y-a.y)*t, a.z+(b.z-a.z)*t, a.w+(b.w-a.w)*t });
    }
    float th = acosf(d);
    float st = sinf(th);
    if (fabsf(st) < 1e-6f) return b;
    float wa = sinf((1.0f-t)*th) / st;
    float wb = sinf(t*th) / st;
    return QuatNorm({ a.x*wa+b.x*wb, a.y*wa+b.y*wb, a.z*wa+b.z*wb, a.w*wa+b.w*wb });
}
// Convencao: forward = rotacionar(quat, (0,0,1)) -> yaw em Y, pitch em X.
static void QuatToAngles(const Quat& q, float& pitch, float& yaw) {
    const float R2D = 57.2957795f;
    Vec3 f = QuatRotate(q, {0, 0, 1});
    yaw   = atan2f(f.x, f.z) * R2D;
    pitch = atan2f(-f.y, sqrtf(f.x*f.x + f.z*f.z)) * R2D;
}
static Quat AnglesToQuat(float pitch, float yaw) {
    const float D2R = 0.0174532925f;
    float hp = pitch * D2R * 0.5f;
    float hy = yaw   * D2R * 0.5f;
    Quat qp = { sinf(hp), 0, 0, cosf(hp) };
    Quat qy = { 0, sinf(hy), 0, cosf(hy) };
    return QuatMul(qy, qp);
}
static bool PlausiblePtr(u64 v) { return v >= 0x100000000ULL && v < 0x10000000000ULL; }
static bool QuatLooksValid(const Quat& q) {
    float m = q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w;
    if (std::isnan(m) || std::isinf(m) || m < 0.5f || m > 1.5f) return false;
    return true;
}

// ============================================================================
// Estado global
// ============================================================================
struct PlayerRow {
    u64 address;
    u64 transform;
    u64 camTransform;
    u64 userID;
    float x, y, z;
    float pitch, yaw;
    float health, maxHealth;
    int team;
    bool is_bot;
    bool have_transform;
    bool have_health;
    char name[32];
};

static task_t g_task = MACH_PORT_NULL;
static std::mutex g_taskMu;
static std::atomic<bool> g_rotation_logged{false};
static std::atomic<bool> g_mg_logged{false};
static std::atomic<bool> g_global_scan_logged{false};
static std::atomic<bool> g_local_logged{false};
static std::atomic<bool> g_budget_logged{false};
static std::atomic<bool> g_mg_validate_logged{false};
static std::atomic<bool> g_transform_dump_logged{false};
static std::atomic<bool> g_loop_heartbeat_logged{false};
static std::atomic<bool> g_health_logged{false};
static std::atomic<bool> g_aim_logged{false};

static std::mutex g_stateMu;
static std::unordered_map<u64, std::pair<float,float>> g_lastAimRot;
static u64 g_cached_list_addr = 0;
static auto g_last_scan_time = std::chrono::steady_clock::now();

static auto g_last_list_attempt = std::chrono::steady_clock::now() - std::chrono::hours(1);
static std::mutex g_list_attempt_mu;

static auto g_last_mg_resolve = std::chrono::steady_clock::now() - std::chrono::hours(1);
static std::mutex g_mg_resolve_mu;
static int g_mg_attempts = 0;
static int g_mg_fail_streak = 0;
static constexpr int kMgResolveCooldownMs     = 5000;
static constexpr int kMgResolveCooldownSlowMs = 30000;
static constexpr int kMgFailBackoffAfter      = 3;

static int g_mg_bad_attempts = 0;
static constexpr int kMgBadThreshold = 3;

static u64 SafeAdd(u64 a, u64 b) { u64 r; return __builtin_add_overflow(a, b, &r) ? 0 : r; }

static u64 now_ms() {
    return (u64)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
static u64 half_budget_deadline(u64 deadline_ms) {
    if (!deadline_ms) return 0;
    u64 now = now_ms();
    if (deadline_ms <= now) return now;
    return now + (deadline_ms - now) / 2;
}

static void grLog(const char* msg) {
    const char* home = getenv("HOME");
    if (!home) return;
    char path[512];
    snprintf(path, sizeof(path), "%s/Documents/onInject.log", home);
    FILE* f = fopen(path, "a");
    if (f) { fprintf(f, "[GameReader] %s\n", msg); fflush(f); fclose(f); }
}

// ============================================================================
// Memoria
// ============================================================================
static bool ReadRaw(task_t t, u64 addr, void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x40000000ULL) return false;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(t, (mach_vm_address_t)addr, (mach_vm_size_t)sz,
                                  (mach_vm_address_t)(uintptr_t)buf, &got) == KERN_SUCCESS
           && got == (mach_vm_size_t)sz;
}
static bool WriteRaw(task_t t, u64 addr, const void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x10000000ULL) return false;
    return mach_vm_write(t, (mach_vm_address_t)addr, (vm_offset_t)(uintptr_t)buf,
                         (mach_msg_type_number_t)sz) == KERN_SUCCESS;
}
static bool Rd(task_t t, u64 a, void* b, size_t s) { return ReadRaw(t, a, b, s); }
static bool Wr(task_t t, u64 a, const void* b, size_t s) { return WriteRaw(t, a, b, s); }

static bool ReadCString(task_t t, u64 addr, char* out, size_t cap) {
    if (!addr || addr < 0x100000000ULL || cap < 2) return false;
    out[0] = 0;
    size_t want = cap - 1;
    if (!Rd(t, addr, out, want)) return false;
    out[want] = 0;
    size_t n = strnlen(out, want);
    if (n < 1) return false;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = (unsigned char)out[i];
        if (c < 0x20 || c == 0x7F) return false;
    }
    return true;
}

static task_t T() {
    std::lock_guard<std::mutex> lk(g_taskMu);
    if (g_task == MACH_PORT_NULL) return MACH_PORT_NULL;
    if (mach_port_mod_refs(mach_task_self(), g_task, MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) return MACH_PORT_NULL;
    return g_task;
}
static void ReleaseTask(task_t t) { if (t != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), t); }
static void InvalidateTask() {
    std::lock_guard<std::mutex> lk(g_taskMu);
    if (g_task != MACH_PORT_NULL) { mach_port_deallocate(mach_task_self(), g_task); g_task = MACH_PORT_NULL; }
}
static bool AttachTask() {
    std::lock_guard<std::mutex> lk(g_taskMu);
    if (g_task == MACH_PORT_NULL) { g_task = mach_task_self(); grLog("AttachTask: injetado no proprio FF"); }
    return true;
}

struct Range { u64 base, size; u32 prot; };

static std::vector<Range> Regions(task_t t, u64 deadline_ms = 0) {
    std::vector<Range> out;
    mach_vm_address_t cur = 0;
    try { out.reserve(1000); } catch (...) { grLog("Regions: reserve falhou"); return out; }
    for (;;) {
        if (deadline_ms && now_ms() > deadline_ms) { grLog("Regions: deadline hit"); break; }
        mach_vm_address_t a = cur;
        mach_vm_size_t sz = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        if (mach_vm_region(t, &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (sz == 0) break;
        if (info.protection & VM_PROT_READ) {
            try { out.push_back({(u64)a, (u64)sz, (u32)info.protection}); } catch (...) { break; }
        }
        u64 next = SafeAdd((u64)a, (u64)sz);
        if (!next || next <= (u64)a) break;
        cur = (mach_vm_address_t)next;
    }
    return out;
}

static std::vector<u64> FindStringAll(task_t t, const char* needle, u64 deadlineMs,
                                     const std::vector<Range>& ranges, int max_count,
                                     bool require_null_term) {
    std::vector<u64> results;
    if (!needle || !*needle || max_count <= 0) return results;
    size_t nl = strlen(needle);
    const size_t CHUNK = 4*1024*1024;
    std::vector<uint8_t> buf(CHUNK);
    for (const auto& r : ranges) {
        if (now_ms() > deadlineMs || (int)results.size() >= max_count) break;
        size_t min_size = nl + (require_null_term ? 1 : 0);
        if (r.size < min_size || r.size > 0x40000000ULL) continue;
        u64 off = 0;
        while (off < r.size && (int)results.size() < max_count) {
            if (now_ms() > deadlineMs) break;
            size_t toRead = (size_t)std::min<u64>(CHUNK, r.size - off);
            if (!toRead) break;
            if (!ReadRaw(t, r.base + off, buf.data(), toRead)) { off += toRead; continue; }
            if (toRead >= nl) {
                const uint8_t* end = buf.data() + (toRead - nl);
                const uint8_t* p = buf.data();
                int tick = 0;
                while (p <= end) {
                    if ((++tick & 0x3FF) == 0 && now_ms() > deadlineMs) break;
                    const void* hit = memchr(p, (uint8_t)needle[0], (size_t)(end - p) + 1);
                    if (!hit) break;
                    const uint8_t* hp = (const uint8_t*)hit;
                    if (memcmp(hp, needle, nl) == 0) {
                        bool null_ok = true;
                        if (require_null_term) {
                            if (hp + nl > buf.data() + toRead - 1) null_ok = false;
                            else if (hp[nl] != 0) null_ok = false;
                        }
                        if (null_ok) {
                            results.push_back(r.base + off + (u64)(hp - buf.data()));
                            if ((int)results.size() >= max_count) return results;
                        }
                    }
                    p = hp + 1;
                }
            }
            off += toRead;
        }
    }
    return results;
}

static std::vector<u64> FindQwordAll(task_t t, u64 val, u64 deadlineMs,
                                    const std::vector<Range>& ranges, int max_count) {
    std::vector<u64> results;
    if (max_count <= 0) return results;
    const size_t CHUNK = 8*1024*1024;
    std::vector<u64> qbuf(CHUNK/8);
    for (const auto& r : ranges) {
        if (now_ms() > deadlineMs || (int)results.size() >= max_count) break;
        if (r.size < 8 || r.size > 0x40000000ULL) continue;
        // Il2CppClass/static fields vivem em memoria gravavel; pular __TEXT e mapped files.
        if (!(r.prot & VM_PROT_WRITE)) continue;
        u64 off = 0;
        while (off < r.size && (int)results.size() < max_count) {
            if (now_ms() > deadlineMs) break;
            u64 abs = r.base + off;
            if (abs & 7ULL) { off += (8 - (abs & 7ULL)); continue; }
            u64 remain = r.size - off;
            size_t toRead = (size_t)std::min<u64>(CHUNK, remain) & ~(size_t)7;
            if (toRead < 8) break;
            if (!ReadRaw(t, abs, qbuf.data(), toRead)) { off += toRead; continue; }
            size_t nq = toRead / 8;
            for (size_t i = 0; i < nq; ++i) {
                if ((i & 0xFFF) == 0 && i > 0 && now_ms() > deadlineMs) break;
                if (qbuf[i] == val) {
                    results.push_back(abs + (u64)i*8);
                    if ((int)results.size() >= max_count) return results;
                }
            }
            off += toRead;
        }
    }
    return results;
}

// ============================================================================
// Il2Cpp class-name helpers
// ============================================================================
static bool ReadClassName(task_t t, u64 object, char* out, size_t cap) {
    u64 klass = 0;
    if (!Rd(t, object, &klass, 8) || !PlausiblePtr(klass)) return false;
    u64 namePtr = 0;
    if (!Rd(t, klass + 0x10, &namePtr, 8) || !PlausiblePtr(namePtr)) return false;
    return ReadCString(t, namePtr, out, cap);
}

// ============================================================================
// Transform nativo: m_CachedPtr -> Transform -> hierarchy/index -> TransformData
// ============================================================================
static bool ReadTransformWorld(task_t t, u64 managedTransform, Vec3& outPos, Quat& outRot) {
    if (!PlausiblePtr(managedTransform)) return false;
    u64 native = 0;
    if (!Rd(t, managedTransform + Offsets::UnityObject_CachedPtr, &native, 8) || !PlausiblePtr(native)) return false;
    u64 hierarchy = 0;
    if (!Rd(t, native + Offsets::NativeTransform_Hierarchy, &hierarchy, 8) || !PlausiblePtr(hierarchy)) return false;
    u32 index = 0;
    if (!Rd(t, native + Offsets::NativeTransform_Index, &index, 4)) return false;
    if (index >= 0x100000u) return false;

    u64 dataPtr = 0, parentPtr = 0;
    if (!Rd(t, hierarchy + Offsets::TransformHierarchy_Data, &dataPtr, 8) || !PlausiblePtr(dataPtr)) return false;
    if (!Rd(t, hierarchy + Offsets::TransformHierarchy_Parents, &parentPtr, 8) || !PlausiblePtr(parentPtr)) return false;

    unsigned char entry[Offsets::TransformData_Stride];
    if (!Rd(t, dataPtr + (u64)index * Offsets::TransformData_Stride, entry, sizeof(entry))) return false;
    Vec3 pos;
    Quat rot;
    memcpy(&pos, entry + Offsets::TransformData_Position, sizeof(pos));
    memcpy(&rot, entry + Offsets::TransformData_Rotation, sizeof(rot));
    if (std::isnan(pos.x) || std::isnan(pos.y) || std::isnan(pos.z)) return false;
    if (std::isnan(rot.x) || std::isnan(rot.y) || std::isnan(rot.z) || std::isnan(rot.w)) return false;

    i32 parent = -1;
    if (!Rd(t, parentPtr + (u64)index*4, &parent, 4)) parent = -1;

    i32 visited[64];
    int visitedCount = 0;
    visited[visitedCount++] = (i32)index;
    int guard = 0;
    while (parent >= 0 && guard++ < 64) {
        if ((u32)parent >= 0x100000u) return false;
        bool cycle = false;
        for (int k = 0; k < visitedCount; ++k) if (visited[k] == parent) { cycle = true; break; }
        if (cycle) break;
        if (visitedCount < 64) visited[visitedCount++] = parent;

        unsigned char pe[Offsets::TransformData_Stride];
        if (!Rd(t, dataPtr + (u64)parent * Offsets::TransformData_Stride, pe, sizeof(pe))) return false;
        Vec3 pp, ps;
        Quat pq;
        memcpy(&pp, pe + Offsets::TransformData_Position, sizeof(pp));
        memcpy(&pq, pe + Offsets::TransformData_Rotation, sizeof(pq));
        memcpy(&ps, pe + Offsets::TransformData_Scale,    sizeof(ps));
        if (std::isnan(pq.x) || std::isnan(pq.y) || std::isnan(pq.z) || std::isnan(pq.w)) return false;

        pos.x *= ps.x; pos.y *= ps.y; pos.z *= ps.z;
        pos = QuatRotate(pq, pos);
        pos.x += pp.x; pos.y += pp.y; pos.z += pp.z;
        rot = QuatMul(QuatNorm(pq), rot);

        i32 next = -1;
        if (!Rd(t, parentPtr + (u64)parent*4, &next, 4)) break;
        parent = next;
    }

    if (std::isnan(pos.x) || std::isnan(pos.y) || std::isnan(pos.z)) return false;
    outPos = pos;
    outRot = QuatNorm(rot);
    return true;
}

// ============================================================================
// Dados replicados (HP)
// ============================================================================
static bool ReadPoolFloat(task_t t, u64 player, u32 index, float& out) {
    u64 pool = 0;
    if (!Rd(t, player + Offsets::ReplicationEntity_PRIDataPool, &pool, 8) || !PlausiblePtr(pool)) return false;
    i32 maxCount = 0;
    if (!Rd(t, pool + Offsets::ReplicationPool_MaxVarCount, &maxCount, 4)) return false;
    if (maxCount <= 0 || (i32)index >= maxCount) return false;
    u64 datas = 0;
    if (!Rd(t, pool + Offsets::ReplicationPool_Datas, &datas, 8) || !PlausiblePtr(datas)) return false;
    u32 len = 0;
    if (!Rd(t, datas + Offsets::ReplicationArray_Length, &len, 4)) return false;
    if (index >= len) return false;
    u64 elem = 0;
    if (!Rd(t, datas + Offsets::ReplicationArray_Elements + (u64)index*8, &elem, 8) || !PlausiblePtr(elem)) return false;
    float v = 0;
    if (!Rd(t, elem + Offsets::ReplicationData_Value, &v, 4)) return false;
    out = v;
    return true;
}
static bool ReadHealth(task_t t, u64 playerAddr, float& hpOut, float& maxOut) {
    float hp = -1.0f, mx = 100.0f;
    bool ok = ReadPoolFloat(t, playerAddr, 0, hp); // CurHP
    if (!ReadPoolFloat(t, playerAddr, 1, mx) || mx <= 0.0f) mx = 100.0f; // MaxHP
    if (!ok || std::isnan(hp) || hp < 0.0f || hp > 1000000.0f) { hpOut = -1.0f; maxOut = 100.0f; return false; }
    hpOut = hp; maxOut = mx;
    return true;
}

// ============================================================================
// MatchGame / lista de jogadores
// ============================================================================
// MatchGame e abstrata e o objeto real e uma subclasse (OOEOLBJEIHL, AKFIPICCGAP...):
// nao da pra exigir nome de classe exato. Validamos a estrutura que realmente usamos:
// mg+0x90 -> JMAGGLCNGIG -> 0x158/0x160 -> List<Player> consistente.
static bool ValidateMG(task_t t, u64 mg) {
    if (!PlausiblePtr(mg)) return false;
    u64 jm = 0;
    if (!Rd(t, mg + Offsets::MatchGame_M_Match, &jm, 8) || !PlausiblePtr(jm)) return false;
    const u64 offs[] = { Offsets::JM_PlayerList, Offsets::JM_PlayerList2, Offsets::JM_PlayerList3 };
    for (u64 off : offs) {
        u64 list = 0;
        if (!Rd(t, jm + off, &list, 8) || !PlausiblePtr(list)) continue;
        u64 items = 0;
        u32 count = 0, amax = 0;
        if (!Rd(t, list + Offsets::List_Data, &items, 8) || !PlausiblePtr(items)) continue;
        if (!Rd(t, list + Offsets::List_Count, &count, 4) || count > 60) continue;
        if (!Rd(t, items + Offsets::Array_Length, &amax, 4) || amax < count) continue;
        if (count == 0) return true; // lista existe mas ainda vazia (match carregando)
        u64 p = 0;
        if (!Rd(t, items + Offsets::Array_Elements, &p, 8) || !PlausiblePtr(p)) continue;
        u64 tr = 0;
        if (!Rd(t, p + Offsets::Entity_CachedTransform, &tr, 8) || !PlausiblePtr(tr)) continue;
        return true;
    }
    return false;
}

static bool ResolveGF(task_t t, u64 namePtr, u64& classBase, u64& staticFields) {
    const u64 no = 0x10; // Il2CppClass.name
    if (namePtr < no) return false;
    u64 cb = namePtr - no;
    u64 verify = 0;
    if (!Rd(t, cb + 0x10, &verify, 8) || verify != namePtr) return false;
    char className[32] = {0};
    if (!ReadCString(t, namePtr, className, sizeof(className))) return false;
    if (strcmp(className, "GameFacade") != 0) return false;

    char buf[256];
    int nearMiss = 0;
    for (u64 so = 0; so < 0x400; so += 8) {
        u64 sfAddr = SafeAdd(cb, so);
        u64 sf = 0;
        if (!Rd(t, sfAddr, &sf, 8)) continue;
        if (!PlausiblePtr(sf)) continue;
        u64 curMatch = 0;
        if (!Rd(t, sf + Offsets::GameFacade_CurrentMatchGame, &curMatch, 8)) continue;
        if (!ValidateMG(t, curMatch)) {
            if (curMatch && nearMiss < 2) {
                char cn[32] = {0};
                ReadClassName(t, curMatch, cn, sizeof(cn));
                snprintf(buf, sizeof(buf), "DIAG MG near-miss mg=0x%llx class='%s' so=0x%llx",
                         (unsigned long long)curMatch, cn, (unsigned long long)so);
                grLog(buf);
                nearMiss++;
            }
            continue;
        }
        classBase = cb; staticFields = sf;
        char cn[32] = {0};
        ReadClassName(t, curMatch, cn, sizeof(cn));
        snprintf(buf, sizeof(buf), "GF resolved so=0x%llx cb=0x%llx sf=0x%llx mg=0x%llx mgclass='%s'",
                 (unsigned long long)so, (unsigned long long)cb,
                 (unsigned long long)sf, (unsigned long long)curMatch, cn);
        grLog(buf);
        return true;
    }
    return false;
}

static u64 ResolveMatchGame(task_t t, u64& gfOut, u64 deadline_ms) {
    gfOut = 0;
    grLog("ResolveMatchGame: inicio");
    u64 regions_deadline = half_budget_deadline(deadline_ms);
    grLog("ResolveMatchGame: chamando Regions");
    auto ranges = Regions(t, regions_deadline);
    char buf[256];
    snprintf(buf, sizeof(buf), "Regiões de memória encontradas: %zu", ranges.size());
    grLog(buf);
    if (ranges.empty()) return 0;
    if (deadline_ms == 0) deadline_ms = now_ms() + 45000ULL;

    grLog("ResolveMatchGame: buscando strings");
    auto all_strs = FindStringAll(t, "GameFacade", deadline_ms, ranges, 64, true);
    if (all_strs.empty()) { grLog("ResolveMatchGame: string GameFacade nao encontrada"); return 0; }
    snprintf(buf, sizeof(buf), "ResolveMatchGame: encontrou %d strings", (int)all_strs.size());
    grLog(buf);

    int refDiag = 0;
    for (u64 gfStr : all_strs) {
        if (now_ms() > deadline_ms) break;
        auto refs = FindQwordAll(t, gfStr, deadline_ms, ranges, 32);
        if (refDiag < 3) {
            snprintf(buf, sizeof(buf), "DIAG gfStr=0x%llx refs=%d", (unsigned long long)gfStr, (int)refs.size());
            grLog(buf);
            refDiag++;
        }
        for (u64 namePtr : refs) {
            u64 cb = 0, sf = 0;
            if (!ResolveGF(t, namePtr, cb, sf)) continue;
            u64 mg = 0;
            if (!Rd(t, sf + Offsets::GameFacade_CurrentMatchGame, &mg, 8)) continue;
            if (!ValidateMG(t, mg)) continue;
            if (!g_mg_validate_logged.exchange(true)) {
                snprintf(buf, sizeof(buf), "DIAG ValidateMG accept: mg=0x%llx sf=0x%llx", (unsigned long long)mg, (unsigned long long)sf);
                grLog(buf);
            }
            gfOut = sf;
            return mg;
        }
    }
    grLog("ResolveMatchGame: todas refs falharam");
    return 0;
}

// valida uma List<Player> gerenciada e (opcional) devolve os ponteiros.
// Nao exige nome de classe exato: Player tem subclasses (PlayerNetwork,
// Player_TrainingHumanTarget, Player_Watching...). Validamos pelo Transform
// cached de cada elemento.
static bool ValidateList(task_t t, u64 listAddr, std::vector<u64>* outPlayers) {
    if (!PlausiblePtr(listAddr)) return false;
    u64 items = 0;
    u32 size = 0;
    if (!Rd(t, listAddr + Offsets::List_Data, &items, 8) || !PlausiblePtr(items)) return false;
    if (!Rd(t, listAddr + Offsets::List_Count, &size, 4)) return false;
    if (size < 1 || size > 60) return false;
    u32 arrayMax = 0;
    if (!Rd(t, items + Offsets::Array_Length, &arrayMax, 4) || arrayMax < size) return false;

    int valid = 0;
    if (outPlayers) outPlayers->clear();
    for (u32 i = 0; i < size && i < 5; ++i) {
        u64 p = 0;
        if (!Rd(t, items + Offsets::Array_Elements + (u64)i*8, &p, 8)) continue;
        if (outPlayers) outPlayers->push_back(p);
        if (!PlausiblePtr(p)) continue;
        u64 tr = 0;
        if (!Rd(t, p + Offsets::Entity_CachedTransform, &tr, 8) || !PlausiblePtr(tr)) continue;
        Vec3 pos; Quat rot;
        if (ReadTransformWorld(t, tr, pos, rot)) valid++;
    }
    return valid >= 1;
}

static u64 FindListFromMG(task_t t, u64 mg, u64 deadline_ms) {
    if (!mg) return 0;
    u64 matchObj = 0;
    if (Rd(t, mg + Offsets::MatchGame_M_Match, &matchObj, 8) && PlausiblePtr(matchObj)) {
        const u64 offs[] = { Offsets::JM_PlayerList, Offsets::JM_PlayerList2, Offsets::JM_PlayerList3 };
        char buf[128];
        for (u64 off : offs) {
            if (deadline_ms && now_ms() > deadline_ms) return 0;
            u64 list = 0;
            if (!Rd(t, matchObj + off, &list, 8) || !PlausiblePtr(list)) continue;
            if (ValidateList(t, list, nullptr)) {
                snprintf(buf, sizeof(buf), "Lista exata em JM+0x%llx = 0x%llx", (unsigned long long)off, (unsigned long long)list);
                grLog(buf);
                return list;
            }
        }
    }

    // fallback: varredura por perto do MatchGame / m_Match
    std::vector<u64> bases = { mg };
    if (matchObj) bases.push_back(matchObj);
    int budget_tick = 0;
    for (u64 base : bases) {
        for (u64 off = 0; off < 0x40000; off += 8) {
            if ((++budget_tick & 0x0F) == 0 && now_ms() > deadline_ms) {
                if (!g_budget_logged.exchange(true)) grLog("FindListFromMG: deadline hit, abortando scan");
                return 0;
            }
            u64 listAddr = 0;
            if (!Rd(t, base + off, &listAddr, 8) || !PlausiblePtr(listAddr)) continue;
            if (ValidateList(t, listAddr, nullptr)) {
                char buf[128];
                snprintf(buf, sizeof(buf), "Lista encontrada por scan em 0x%llx (base 0x%llx +0x%llx)",
                         (unsigned long long)listAddr, (unsigned long long)base, (unsigned long long)off);
                grLog(buf);
                return listAddr;
            }
        }
    }
    return 0;
}

static u64 FindPlayerListGlobal(task_t t, u64 deadline_ms) {
    u64 regions_deadline = half_budget_deadline(deadline_ms);
    auto ranges = Regions(t, regions_deadline);
    if (ranges.empty()) return 0;
    grLog("Iniciando varredura global...");
    const size_t CHUNK_SIZE = 4 * 1024 * 1024;
    std::vector<uint8_t> buffer(CHUNK_SIZE);
    for (const auto& r : ranges) {
        if (r.size < 0x1000) continue;
        for (u64 off = 0; off < r.size; off += CHUNK_SIZE) {
            if (now_ms() > deadline_ms) { grLog("FindPlayerListGlobal: deadline hit"); return 0; }
            size_t to_read = (size_t)std::min<u64>(CHUNK_SIZE, r.size - off);
            if (!ReadRaw(t, r.base + off, buffer.data(), to_read)) continue;
            if (to_read < 0x20) continue;
            for (size_t i = 0; i + 0x20 <= to_read; i += 8) {
                if (now_ms() > deadline_ms) { grLog("FindPlayerListGlobal: deadline hit no chunk"); return 0; }
                u64 list_addr = r.base + off + i;
                u64 items = 0;
                u32 size = 0;
                memcpy(&items, buffer.data() + i + 0x10, 8);
                memcpy(&size,  buffer.data() + i + 0x18, 4);
                if (size < 1 || size > 60) continue;
                if (items < 0x100000000ULL || items >= 0x10000000000ULL) continue;
                if (ValidateList(t, list_addr, nullptr)) {
                    char buf[128];
                    snprintf(buf, sizeof(buf), "GLOBAL: Lista em 0x%llx (cnt=%u)", (unsigned long long)list_addr, size);
                    grLog(buf);
                    return list_addr;
                }
            }
        }
    }
    grLog("FALHA: varredura global não encontrou lista");
    return 0;
}

// ============================================================================
// Leitura de jogadores
// ============================================================================
static bool ReadQuat(task_t t, u64 addr, Quat& q) {
    return Rd(t, addr, &q, sizeof(q));
}

static u64 PickLocalPlayer(task_t t, std::vector<PlayerRow>& rows, u64 gf) {
    // 1) caminho exato: UserID do Player == GameFacade.LocalPlayerUserID
    if (gf) {
        u64 uid = 0;
        if (Rd(t, gf + Offsets::GameFacade_LocalPlayerUserID, &uid, 8) && uid != 0) {
            for (const auto& p : rows) if (p.userID == uid) return p.address;
        }
    }
    // 2) fallback: maior variacao de mira entre frames
    u64 bestDeltaAddr = 0;
    float bestDelta = 0.5f;
    for (const auto& p : rows) {
        if (p.is_bot || !p.have_transform) continue;
        if (p.have_health && p.health <= 0.0f) continue;
        auto it = g_lastAimRot.find(p.address);
        if (it != g_lastAimRot.end()) {
            float dp = p.pitch - it->second.first;
            float dy = p.yaw   - it->second.second;
            float delta = sqrtf(dp*dp + dy*dy);
            if (delta > bestDelta) { bestDelta = delta; bestDeltaAddr = p.address; }
        }
        g_lastAimRot[p.address] = {p.pitch, p.yaw};
    }
    if (bestDeltaAddr) return bestDeltaAddr;
    // 3) fallback: primeiro player valido nao-bot
    for (const auto& p : rows) {
        if (!p.is_bot && p.have_transform) return p.address;
    }
    return 0;
}

static int WalkPlayers(task_t t, u64 mg, u64 gf, u64& localOut, std::vector<PlayerRow>& out) {
    localOut = 0;
    out.clear();
    u64 listAddr = 0;
    { std::lock_guard<std::mutex> lk(g_stateMu); listAddr = g_cached_list_addr; }
    if (!listAddr) {
        bool should_try_list = false;
        {
            std::lock_guard<std::mutex> lk(g_list_attempt_mu);
            auto now = std::chrono::steady_clock::now();
            if (std::chrono::duration_cast<std::chrono::milliseconds>(now - g_last_list_attempt).count() >= 1000) {
                g_last_list_attempt = now;
                should_try_list = true;
            }
        }
        if (should_try_list) {
            u64 deadline = now_ms() + 200;
            listAddr = FindListFromMG(t, mg, deadline);
        }
        if (!listAddr) {
            bool should_scan = false;
            {
                std::lock_guard<std::mutex> lk(g_stateMu);
                auto now = std::chrono::steady_clock::now();
                if (std::chrono::duration_cast<std::chrono::seconds>(now - g_last_scan_time).count() >= 5) {
                    g_last_scan_time = now;
                    should_scan = true;
                }
            }
            if (should_scan) {
                u64 deadline = now_ms() + 1500;
                listAddr = FindPlayerListGlobal(t, deadline);
                if (listAddr) { std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = listAddr; }
            }
        } else {
            std::lock_guard<std::mutex> lk(g_stateMu);
            g_cached_list_addr = listAddr;
        }
        if (!listAddr) return 0;
    }

    u64 items = 0;
    u32 cnt = 0;
    if (!Rd(t, listAddr + Offsets::List_Data, &items, 8) || !PlausiblePtr(items)) {
        std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0; return 0;
    }
    if (!Rd(t, listAddr + Offsets::List_Count, &cnt, 4) || cnt < 1 || cnt > 60) {
        std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0; return 0;
    }

    out.reserve((size_t)cnt);
    for (u32 i = 0; i < cnt; ++i) {
        u64 p = 0;
        if (!Rd(t, items + Offsets::Array_Elements + (u64)i*8, &p, 8) || !PlausiblePtr(p)) continue;

        u64 tr = 0;
        if (!Rd(t, p + Offsets::Entity_CachedTransform, &tr, 8) || !PlausiblePtr(tr)) continue;
        Vec3 pos;
        Quat rot;
        if (!ReadTransformWorld(t, tr, pos, rot)) continue;

        PlayerRow pr{};
        pr.address = p;
        pr.transform = tr;
        pr.x = pos.x; pr.y = pos.y; pr.z = pos.z;
        pr.have_transform = true;

        // mira: m_CurrentAimRotation (0x1A8C) -> fallback <AKKPEKIHGAH> (0x614) -> rotacao do transform
        Quat aim;
        if (ReadQuat(t, p + Offsets::Player_CurrentAimRotation, aim) && QuatLooksValid(aim)) {
            QuatToAngles(aim, pr.pitch, pr.yaw);
        } else if (ReadQuat(t, p + Offsets::Player_AimRotation, aim) && QuatLooksValid(aim)) {
            QuatToAngles(aim, pr.pitch, pr.yaw);
        } else {
            QuatToAngles(rot, pr.pitch, pr.yaw);
        }

        i32 team = 0;
        if (Rd(t, p + Offsets::Player_TeamIndex, &team, 4)) pr.team = team;
        unsigned char bot = 0;
        if (Rd(t, p + Offsets::Player_IsClientBot, &bot, 1)) pr.is_bot = (bot != 0);
        u64 uid = 0;
        if (Rd(t, p + Offsets::Player_UserID, &uid, 8)) pr.userID = uid;

        pr.have_health = ReadHealth(t, p, pr.health, pr.maxHealth);

        u64 namePtr = 0;
        if (Rd(t, p + Offsets::Player_NickName, &namePtr, 8) && PlausiblePtr(namePtr)) {
            ReadCString(t, namePtr, pr.name, sizeof(pr.name));
        } else if (Rd(t, p + Offsets::Player_OriginalNickName, &namePtr, 8) && PlausiblePtr(namePtr)) {
            ReadCString(t, namePtr, pr.name, sizeof(pr.name));
        }

        u64 cam = 0;
        if (Rd(t, p + Offsets::Player_MainCameraTransform, &cam, 8) && PlausiblePtr(cam)) pr.camTransform = cam;

        if (!g_transform_dump_logged.exchange(true)) {
            char buf[512];
            snprintf(buf, sizeof(buf),
                     "DIAG Transform p=0x%llx tr=0x%llx pos=(%.1f, %.1f, %.1f) rotQ=(%.2f,%.2f,%.2f,%.2f) aim=(%.1f,%.1f) hp=%.1f/%.1f team=%d bot=%d uid=0x%llx",
                     (unsigned long long)p, (unsigned long long)tr, pr.x, pr.y, pr.z,
                     rot.x, rot.y, rot.z, rot.w, pr.pitch, pr.yaw, pr.health, pr.maxHealth,
                     pr.team, (int)pr.is_bot, (unsigned long long)pr.userID);
            grLog(buf);
        }
        if (pr.have_health && !g_health_logged.exchange(true)) {
            char buf[192];
            snprintf(buf, sizeof(buf), "DIAG HP pool: cur=%.1f max=%.1f (p=0x%llx)", pr.health, pr.maxHealth, (unsigned long long)p);
            grLog(buf);
        }

        out.push_back(pr);
    }

    {
        std::lock_guard<std::mutex> lk(g_stateMu);
        localOut = PickLocalPlayer(t, out, gf);
        if (!g_local_logged.exchange(true)) {
            char buf[256];
            if (localOut) {
                u64 uid = 0;
                for (const auto& p : out) if (p.address == localOut) { uid = p.userID; break; }
                snprintf(buf, sizeof(buf), "Jogadores: %d. Local Player: 0x%llx (uid=0x%llx, MatchGameGF=0x%llx)",
                         (int)out.size(), (unsigned long long)localOut, (unsigned long long)uid, (unsigned long long)gf);
            } else {
                snprintf(buf, sizeof(buf), "Jogadores: %d. ALERTA: Local Player NAO ACHADO.", (int)out.size());
            }
            grLog(buf);
        }
    }
    return (int)out.size();
}

// ============================================================================
// W2S
// ============================================================================
static void VecToAngles(float dx, float dy, float dz, float& pitch, float& yaw) {
    const float R2D = 57.2957795f;
    float horiz = sqrtf(dx*dx + dz*dz);
    yaw   = atan2f(dx, dz)  * R2D;
    pitch = atan2f(-dy, horiz) * R2D;
}
static bool W2S(float wx, float wy, float wz, float cx, float cy, float cz,
                float pitch, float yaw, float fovDeg, float sw, float sh, float& ox, float& oy) {
    float dx = wx - cx, dy = wy - cy, dz = wz - cz;
    // Leva o delta do mundo para o espaco local da camera: x=direita, y=cima, z=frente.
    Quat q = AnglesToQuat(pitch, yaw);
    Quat qInv = { -q.x, -q.y, -q.z, q.w };
    Vec3 local = QuatRotate(qInv, { dx, dy, dz });
    if (local.z <= 0.1f) return false;
    const float PI = 3.14159265f;
    float fov = (fovDeg >= 20.0f && fovDeg <= 120.0f) ? fovDeg : 60.0f;
    float focal = (sh * 0.5f) / tanf(fov * PI / 360.0f);
    ox = sw * 0.5f + (local.x / local.z) * focal;
    oy = sh * 0.5f - (local.y / local.z) * focal;
    return true;
}

// ============================================================================
// GameReader
// ============================================================================
GameReader& GameReader::Instance() { static GameReader g; return g; }
GameReader::~GameReader() { Stop(); InvalidateTask(); }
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
    grLog("LoopThread: iniciado");
    while (running_.load()) {
        try {
            task_t t = T();
            if (!t) {
                taskOk_.store(false);
                { std::lock_guard<std::mutex> lk(mu_); entities_.clear(); count_.store(0); }
                AttachTask();
                std::this_thread::sleep_for(std::chrono::milliseconds(500));
                continue;
            }
            taskOk_.store(true);
            if (!g_loop_heartbeat_logged.exchange(true)) grLog("LoopThread: task port OK, iniciando busca de MatchGame");

            u64 mg = mg_.load();
            u64 gf = gf_.load();
            bool mg_valid = mg && ValidateMG(t, mg);
            if (!mg_valid) {
                int cooldown = (g_mg_fail_streak >= kMgFailBackoffAfter) ? kMgResolveCooldownSlowMs : kMgResolveCooldownMs;
                bool should_resolve = false;
                {
                    std::lock_guard<std::mutex> lk(g_mg_resolve_mu);
                    auto now = std::chrono::steady_clock::now();
                    if (std::chrono::duration_cast<std::chrono::milliseconds>(now - g_last_mg_resolve).count() >= cooldown) should_resolve = true;
                }
                if (!should_resolve) {
                    { std::lock_guard<std::mutex> lk(mu_); entities_.clear(); count_.store(0); }
                    ReleaseTask(t);
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                    continue;
                }
                u64 budget_ms = (g_mg_attempts == 0) ? 45000ULL : 5000ULL;
                u64 deadline = now_ms() + budget_ms;
                g_mg_attempts++;
                u64 newGf = 0;
                mg = ResolveMatchGame(t, newGf, deadline);
                gf = newGf;
                mg_.store(mg);
                gf_.store(gf);
                { std::lock_guard<std::mutex> lk(g_mg_resolve_mu); g_last_mg_resolve = std::chrono::steady_clock::now(); }
                if (mg) {
                    g_mg_fail_streak = 0;
                    failStreak = 0;
                    if (!g_mg_logged.exchange(true)) {
                        char buf[128];
                        snprintf(buf, sizeof(buf), "MatchGame resolvido em 0x%llx (attempt=%d)", (unsigned long long)mg, g_mg_attempts);
                        grLog(buf);
                    }
                } else {
                    g_mg_fail_streak++;
                    if (++failStreak > 60) {
                        taskOk_.store(false);
                        InvalidateTask();
                        failStreak = 0;
                        AttachTask();
                        std::lock_guard<std::mutex> lk(mu_);
                        entities_.clear();
                        count_.store(0);
                    }
                }
            }

            if (mg) {
                u64 local = 0;
                std::vector<PlayerRow> rows;
                int n = WalkPlayers(t, mg, gf, local, rows);
                if (n == 0) {
                    g_mg_bad_attempts++;
                    if (g_mg_bad_attempts >= kMgBadThreshold) {
                        char buf[128];
                        snprintf(buf, sizeof(buf), "MG guard: %d ciclos sem jogadores, invalidando mg=0x%llx", g_mg_bad_attempts, (unsigned long long)mg);
                        grLog(buf);
                        mg_.store(0);
                        g_mg_bad_attempts = 0;
                        std::lock_guard<std::mutex> lk(g_stateMu);
                        g_cached_list_addr = 0;
                    }
                } else {
                    g_mg_bad_attempts = 0;
                }

                local_.store(local);
                count_.store(n);
                oll_screen_size(screenW, screenH);
                if (screenW < 1 || screenH < 1) { screenW = 390; screenH = 844; }

                // camera do player local (MainCameraTransform) -> origem e angulos do W2S
                const PlayerRow* localRow = nullptr;
                for (const auto& r : rows) if (r.address == local) { localRow = &r; break; }

                Vec3 camPos = {0, 0, 0};
                float viewPitch = 0, viewYaw = 0;
                float viewFov = GetConfig().fov;
                bool haveView = false;
                if (localRow) {
                    Quat camRot;
                    if (localRow->camTransform && ReadTransformWorld(t, localRow->camTransform, camPos, camRot)) {
                        QuatToAngles(camRot, viewPitch, viewYaw);
                        haveView = true;
                    } else {
                        camPos = { localRow->x, localRow->y, localRow->z };
                        viewPitch = localRow->pitch;
                        viewYaw = localRow->yaw;
                        haveView = true;
                    }
                }

                std::vector<FFEntity> ents;
                for (const auto& r : rows) {
                    if (r.address == local || !r.have_transform) continue;
                    if (!haveView) continue;
                    FFEntity e{};
                    e.address = r.address;
                    e.health = r.health;
                    e.team = r.team;
                    float fx, fy, hx, hy;
                    bool fok = W2S(r.x, r.y, r.z, camPos.x, camPos.y, camPos.z, viewPitch, viewYaw, viewFov, screenW, screenH, fx, fy);
                    bool hok = W2S(r.x, r.y + 1.6f, r.z, camPos.x, camPos.y, camPos.z, viewPitch, viewYaw, viewFov, screenW, screenH, hx, hy);
                    if (!fok || !hok || hx < -100 || hx > screenW + 100 || fy < -100 || hy > screenH + 100) continue;
                    e.screen_x = fx; e.screen_y = fy;
                    e.head_x = hx;   e.head_y = hy;
                    e.visible = true;
                    float dx = r.x - camPos.x, dy = r.y - camPos.y, dz = r.z - camPos.z;
                    e.distance = sqrtf(dx*dx + dy*dy + dz*dz);
                    if (r.name[0]) { strncpy(e.name, r.name, sizeof(e.name) - 1); e.name[sizeof(e.name) - 1] = 0; }
                    ents.push_back(e);
                }
                { std::lock_guard<std::mutex> lk(mu_); entities_ = std::move(ents); }
            } else {
                std::lock_guard<std::mutex> lk(mu_);
                entities_.clear();
                count_.store(0);
            }
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
        } catch (...) {
            grLog("LoopThread: EXCECAO capturada, reiniciando loop");
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }
}

void GameReader::AimbotThread() {
    while (running_.load()) {
        try {
            task_t t = T();
            if (!t) { std::this_thread::sleep_for(std::chrono::milliseconds(200)); continue; }
            FFConfig cfg = GetConfig();
            u64 local = local_.load();
            if (!cfg.aimbot || !local) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(50)); continue; }
            u64 mg = mg_.load();
            u64 gf = gf_.load();
            if (!mg) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue; }

            u64 localOut = 0;
            std::vector<PlayerRow> rows;
            if (WalkPlayers(t, mg, gf, localOut, rows) <= 0 || localOut != local) {
                ReleaseTask(t);
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
                continue;
            }
            const PlayerRow* lp = nullptr;
            for (const auto& r : rows) if (r.address == local) { lp = &r; break; }
            if (!lp || !lp->have_transform) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(50)); continue; }

            // selecao de alvo por angulo real entre a mira atual e a direcao do alvo (dot product)
            Vec3 curFwd = QuatRotate(AnglesToQuat(lp->pitch, lp->yaw), {0, 0, 1});
            float bestAng = cfg.aimbot_fov;
            u64 bestP = 0;
            float bestPitch = 0, bestYaw = 0;
            for (const auto& r : rows) {
                if (r.address == local || r.is_bot || r.team == lp->team || !r.have_transform) continue;
                if (r.have_health && r.health <= 0.0f) continue;
                float dx = r.x - lp->x;
                float dy = (r.y + 1.5f) - lp->y;
                float dz = r.z - lp->z;
                float len = sqrtf(dx*dx + dy*dy + dz*dz);
                if (len < 0.001f) continue;
                float dot = (dx*curFwd.x + dy*curFwd.y + dz*curFwd.z) / len;
                if (dot < -1.0f) dot = -1.0f;
                if (dot >  1.0f) dot =  1.0f;
                float angDeg = acosf(dot) * 57.2957795f;
                if (angDeg < bestAng) {
                    bestAng = angDeg;
                    bestP = r.address;
                    VecToAngles(dx, dy, dz, bestPitch, bestYaw);
                }
            }

            if (bestP) {
                // mira atual -> alvo, com slerp
                Quat cur = {0, 0, 0, 1};
                if (!ReadQuat(t, local + Offsets::Player_CurrentAimRotation, cur) || !QuatLooksValid(cur)) {
                    if (!ReadQuat(t, local + Offsets::Player_AimRotation, cur) || !QuatLooksValid(cur)) cur = {0, 0, 0, 1};
                }
                Quat target = AnglesToQuat(bestPitch, bestYaw);
                float s = cfg.aimbot_smooth < 1.0f ? 1.0f : cfg.aimbot_smooth;
                Quat nq = QuatSlerp(cur, target, 1.0f / s);
                bool ok = Wr(t, local + Offsets::Player_CurrentAimRotation, &nq, sizeof(nq));
                if (!g_aim_logged.exchange(true)) {
                    char buf[256];
                    float np, ny;
                    QuatToAngles(nq, np, ny);
                    snprintf(buf, sizeof(buf),
                             "DIAG aim write=%s cur=(%.2f,%.2f,%.2f,%.2f) target=(%.2f,%.2f,%.2f,%.2f) new=(%.2f,%.2f,%.2f,%.2f) ang=(%.1f,%.1f)",
                             ok ? "OK" : "FAIL",
                             cur.x, cur.y, cur.z, cur.w,
                             target.x, target.y, target.z, target.w,
                             nq.x, nq.y, nq.z, nq.w, np, ny);
                    grLog(buf);
                }
            }
            ReleaseTask(t);
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        } catch (...) {
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        }
    }
}
} // namespace oll