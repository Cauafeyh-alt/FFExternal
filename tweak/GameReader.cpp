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

static std::atomic<u64> g_name_off{0};
static u64 g_transform_off = Offsets::Player_MainCameraTransform;
static u64 g_position_off  = Offsets::Transform_Position;
static const u64 kHealthFallbackOffsets[] = { 0x4A8ULL, 0x4ACULL, 0x4B0ULL, 0x440ULL, 0x438ULL };

struct PlayerRow { u64 address; u64 transform; float x, y, z; float pitch, yaw; float health; int team; bool is_bot; bool have_transform; char name[32]; };

static task_t g_task = MACH_PORT_NULL;
static std::mutex g_taskMu;
static std::atomic<bool> g_rotation_logged{false};
static std::atomic<bool> g_mg_logged{false};
static std::atomic<bool> g_global_scan_logged{false};
static std::atomic<bool> g_local_logged{false};
static std::atomic<bool> g_name_scan_logged{false};
static std::atomic<bool> g_budget_logged{false};
static std::atomic<bool> g_gf_string_diag_logged{false};
static std::atomic<bool> g_gf_class_diag_logged{false};
static std::atomic<bool> g_mg_validate_logged{false};
static std::atomic<bool> g_refdiag_logged{false};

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

static u64 SafeAdd(u64 a, u64 b) { u64 r; return __builtin_add_overflow(a,b,&r)?0:r; }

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

static bool ReadRaw(task_t t, u64 addr, void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x40000000ULL) return false;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(t, (mach_vm_address_t)addr, (mach_vm_size_t)sz, (mach_vm_address_t)(uintptr_t)buf, &got) == KERN_SUCCESS && got == (mach_vm_size_t)sz;
}
static bool WriteRaw(task_t t, u64 addr, const void* buf, u64 sz) {
    if (t == MACH_PORT_NULL || !buf || !sz || sz > 0x10000000ULL) return false;
    return mach_vm_write(t, (mach_vm_address_t)addr, (vm_offset_t)(uintptr_t)buf, (mach_msg_type_number_t)sz) == KERN_SUCCESS;
}
static bool Rd(task_t t, u64 a, void* b, size_t s) { return ReadRaw(t,a,b,s); }
static bool Wr(task_t t, u64 a, const void* b, size_t s) { return WriteRaw(t,a,b,s); }

static void dump_hex32(task_t t, u64 addr, char* out, size_t out_cap) {
    if (!out || out_cap < 4) return;
    if (t == MACH_PORT_NULL || addr < 0x100000000ULL) { snprintf(out, out_cap, "(bad addr)"); return; }
    uint8_t buf[32] = {0};
    mach_vm_size_t got = 0;
    if (mach_vm_read_overwrite(t, (mach_vm_address_t)addr, 32,
                               (mach_vm_address_t)(uintptr_t)buf, &got) != KERN_SUCCESS
        || got != 32) { snprintf(out, out_cap, "(read fail @0x%llx)", (unsigned long long)addr); return; }
    size_t off = 0;
    for (size_t i = 0; i < 32 && off + 4 < out_cap; i++) off += snprintf(out + off, out_cap - off, "%02x ", buf[i]);
}

static bool ReadCString(task_t t, u64 addr, char* out, size_t cap) {
    if (!addr || addr < 0x100000000ULL || cap < 2) return false;
    out[0] = 0; size_t want = cap - 1;
    if (!Rd(t, addr, out, want)) return false;
    out[want] = 0; size_t n = strnlen(out, want);
    if (n < 2 || n > 24) return false;
    for (size_t i = 0; i < n; ++i) { unsigned char c = (unsigned char)out[i]; if (c < 0x20 || c == 0x7F) return false; }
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

struct Range { u64 base, size; };

static std::vector<Range> Regions(task_t t, u64 deadline_ms = 0) {
    std::vector<Range> out; mach_vm_address_t cur = 0;
    for (;;) {
        if (deadline_ms && now_ms() > deadline_ms) { grLog("Regions: deadline hit, abortando region walk"); break; }
        mach_vm_address_t a = cur; mach_vm_size_t sz = 0;
        vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        if (mach_vm_region(t, &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        if (sz == 0) break;
        if (info.protection & VM_PROT_READ) out.push_back({(u64)a,(u64)sz});
        u64 next = SafeAdd((u64)a, (u64)sz); if (!next || next <= (u64)a) break; cur = (mach_vm_address_t)next;
    }
    return out;
}

// v9.16: FindStringAll com terminador nulo obrigatório. Retorna até max_count
// endereços onde needle\0 aparece na memória. GameFacade real aparece em ≥2 lugares
// (metadata name table + reflection cache), precisamos de todas.
static std::vector<u64> FindStringAll(task_t t, const char* needle,
                                       u64 deadlineMs,
                                       const std::vector<Range>& ranges,
                                       int max_count,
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

// v9.16: FindQwordAll — retorna até max_count endereços onde val aparece.
// Pra achar todas as refs a uma string "GameFacade", pode haver várias
// (Il2CppClass.name, reflection cache, metadata lookup, etc).
static std::vector<u64> FindQwordAll(task_t t, u64 val,
                                      u64 deadlineMs,
                                      const std::vector<Range>& ranges,
                                      int max_count) {
    std::vector<u64> results;
    if (max_count <= 0) return results;
    const size_t CHUNK = 8*1024*1024;
    std::vector<u64> qbuf(CHUNK/8);

    for (const auto& r : ranges) {
        if (now_ms() > deadlineMs || (int)results.size() >= max_count) break;
        if (r.size < 8 || r.size > 0x40000000ULL) continue;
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

// v9.16: ValidateMG strong (List completa).
static bool ValidateMG(task_t t, u64 mg) {
    if (!mg || mg < 0x100000000ULL || mg >= 0x10000000000ULL) return false;
    u64 m = 0;
    if (!Rd(t, mg + Offsets::MatchGame_M_Match, &m, 8)) return false;
    if (m < 0x100000000ULL || m >= 0x10000000000ULL) return false;
    u64 items = 0; u32 count = 0;
    if (!Rd(t, m + 0x10, &items, 8)) return false;
    if (items < 0x100000000ULL || items >= 0x10000000000ULL) return false;
    if (!Rd(t, m + 0x18, &count, 4)) return false;
    if (count < 1 || count > 60) return false;
    u64 array_data = 0; u32 array_max = 0;
    if (!Rd(t, items + 0x10, &array_data, 8)) return false;
    if (array_data < 0x100000000ULL || array_data >= 0x10000000000ULL) return false;
    if (!Rd(t, items + 0x18, &array_max, 4)) return false;
    if (array_max < count) return false;
    return true;
}

// v9.16: ResolveGF com diag de ref. Testa nameOffs variados
// (nome pode estar em +0x10, +0x18, +0x08 dependendo do layout il2cpp).
// sfOff range 0x00..0x400 step 8.
static bool ResolveGF(task_t t, u64 namePtr, u64& classBase, u64& staticFields) {
    static const u64 nameOffs[] = { 0x10, 0x18, 0x08, 0x20, 0x80, 0x88, 0x90 };
    const u64 sf_start = 0x00;
    const u64 sf_end   = 0x400;
    const u64 sf_step  = 0x08;
    char buf[512];
    int near_miss_count = 0;

    for (u64 no : nameOffs) {
        if (namePtr < no) continue;
        u64 cb = namePtr - no;
        for (u64 so = sf_start; so < sf_end; so += sf_step) {
            u64 sfAddr = SafeAdd(cb, so);
            u64 sf = 0;
            if (!Rd(t, sfAddr, &sf, 8)) continue;
            if (sf < 0x100000000ULL || sf >= 0x10000000000ULL) continue;
            u64 curGame = 0, curMatch = 0;
            if (!Rd(t, sf + 0x00, &curGame, 8)) continue;
            if (!Rd(t, sf + 0x08, &curMatch, 8)) continue;
            if (curMatch < 0x100000000ULL || curMatch >= 0x10000000000ULL) continue;
            if (curMatch == cb || curMatch == sf || curMatch == no) continue;
            if (!ValidateMG(t, curMatch)) {
                near_miss_count++;
                if (near_miss_count <= 4) {
                    snprintf(buf, sizeof(buf),
                             "DIAG near-miss no=0x%llx so=0x%llx cb=0x%llx sf=0x%llx curGame=0x%llx curMatch=0x%llx",
                             (unsigned long long)no, (unsigned long long)so,
                             (unsigned long long)cb, (unsigned long long)sf,
                             (unsigned long long)curGame, (unsigned long long)curMatch);
                    grLog(buf);
                }
                continue;
            }
            classBase = cb; staticFields = sf;
            snprintf(buf, sizeof(buf),
                     "GF resolved no=0x%llx so=0x%llx cb=0x%llx sf=0x%llx curGame=0x%llx mg=0x%llx",
                     (unsigned long long)no, (unsigned long long)so,
                     (unsigned long long)cb, (unsigned long long)sf,
                     (unsigned long long)curGame, (unsigned long long)curMatch);
            grLog(buf);
            return true;
        }
    }
    return false;
}

// v9.16: ResolveMatchGame itera sobre TODAS as strings "GameFacade\0" achadas
// e TODAS as refs a cada uma. Resolve o problema do v9.15 onde a string
// errada foi achada e o FindQword retornou ref pra essa string errada.
static u64 ResolveMatchGame(task_t t, u64& gfOut, u64 deadline_ms) {
    gfOut = 0;
    u64 regions_deadline = half_budget_deadline(deadline_ms);
    auto ranges = Regions(t, regions_deadline);
    char buf[512];
    snprintf(buf, sizeof(buf), "Regiões de memória encontradas: %zu", ranges.size());
    grLog(buf);

    if (ranges.empty()) { grLog("FALHA: nenhuma região de memória"); return 0; }

    if (deadline_ms == 0) deadline_ms = now_ms() + 45000ULL;

    auto all_strs = FindStringAll(t, "GameFacade", deadline_ms, ranges, 64, true);
    snprintf(buf, sizeof(buf), "DIAG GameFacade found %d instances", (int)all_strs.size());
    grLog(buf);

    if (all_strs.empty()) {
        grLog("FALHA: string 'GameFacade' nao encontrada");
        return 0;
    }

    if (!g_gf_string_diag_logged.exchange(true)) {
        int shown = 0;
        for (u64 s : all_strs) {
            if (shown++ >= 4) break;
            char bytes[40] = {0};
            if (Rd(t, s, bytes, 32)) {
                snprintf(buf, sizeof(buf), "DIAG str[%d] @0x%llx = '%.16s'",
                         shown - 1, (unsigned long long)s, bytes);
                grLog(buf);
            }
        }
    }

    int total_refs = 0;
    int refs_with_nameptr_ok = 0;

    for (u64 gfStr : all_strs) {
        if (now_ms() > deadline_ms) break;

        auto refs = FindQwordAll(t, gfStr, deadline_ms, ranges, 8);
        snprintf(buf, sizeof(buf), "DIAG gfStr=0x%llx has %d refs",
                 (unsigned long long)gfStr, (int)refs.size());
        grLog(buf);

        for (u64 namePtr : refs) {
            total_refs++;
            u64 verify = 0;
            bool verified = Rd(t, namePtr, &verify, 8) && verify == gfStr;
            if (verified) refs_with_nameptr_ok++;

            if (!g_refdiag_logged.exchange(true)) {
                snprintf(buf, sizeof(buf),
                         "DIAG namePtr=0x%llx *(namePtr)=0x%llx verify=%s",
                         (unsigned long long)namePtr,
                         (unsigned long long)verify,
                         verified ? "OK" : "MISMATCH");
                grLog(buf);
            }

            u64 cb = 0, sf = 0;
            if (!ResolveGF(t, namePtr, cb, sf)) continue;

            u64 mg = 0;
            if (!Rd(t, sf + 0x8, &mg, 8)) continue;
            if (!ValidateMG(t, mg)) continue;

            if (!g_mg_validate_logged.exchange(true)) {
                u64 m = 0, it = 0; u32 ct = 0, am = 0;
                Rd(t, mg + Offsets::MatchGame_M_Match, &m, 8);
                Rd(t, m + 0x10, &it, 8);
                Rd(t, m + 0x18, &ct, 4);
                Rd(t, it + 0x18, &am, 4);
                snprintf(buf, sizeof(buf),
                         "DIAG ValidateMG accept: mg=0x%llx m=0x%llx items=0x%llx count=%u array_max=%u",
                         (unsigned long long)mg, (unsigned long long)m,
                         (unsigned long long)it, ct, am);
                grLog(buf);
            }

            gfOut = sf;
            snprintf(buf, sizeof(buf),
                     "DIAG RESOLVED via gfStr=0x%llx namePtr=0x%llx cb=0x%llx sf=0x%llx mg=0x%llx",
                     (unsigned long long)gfStr, (unsigned long long)namePtr,
                     (unsigned long long)cb, (unsigned long long)sf,
                     (unsigned long long)mg);
            grLog(buf);
            return mg;
        }
    }

    snprintf(buf, sizeof(buf), "FALHA: %d strings, %d refs, %d namePtr_ok — nenhuma resolveu",
             (int)all_strs.size(), total_refs, refs_with_nameptr_ok);
    grLog(buf);
    return 0;
}

static bool IsValidPlayer(task_t t, u64 p, u64& out_tr_off, u64& out_pos_off, u64 deadline_ms = 0) {
    if (!p || p < 0x100000000ULL || p >= 0x10000000000ULL) return false;
    for (u64 poff = 0x20; poff < 0x1000; poff += 8) {
        if (deadline_ms && now_ms() > deadline_ms) return false;
        u64 tr = 0; if (!Rd(t, p + poff, &tr, 8)) continue;
        if (tr < 0x100000000ULL || tr >= 0x10000000000ULL || tr == p || tr == p + 8) continue;
        for (u64 v_off : {0x38ULL, 0x90ULL}) {
            float pos[3]; if (!Rd(t, tr + v_off, pos, sizeof(pos))) continue;
            if (std::isnan(pos[0]) || std::isinf(pos[0]) || std::isnan(pos[1]) || std::isinf(pos[1]) || std::isnan(pos[2]) || std::isinf(pos[2])) continue;
            if (fabsf(pos[0]) < 0.5f && fabsf(pos[1]) < 0.5f && fabsf(pos[2]) < 0.5f) continue;
            if (fabsf(pos[0]) > 500 || fabsf(pos[1]) > 500 || fabsf(pos[2]) > 500) continue;
            float rot[4]; if (!Rd(t, tr + Offsets::Transform_Rotation, rot, sizeof(rot))) continue;
            bool rot_ok = true;
            for (int k = 0; k < 4; k++) if (std::isnan(rot[k]) || std::isinf(rot[k])) { rot_ok = false; break; }
            if (!rot_ok) continue;
            if (fabsf(rot[0]) > 720 || fabsf(rot[1]) > 720) {
                float mag = rot[0]*rot[0] + rot[1]*rot[1] + rot[2]*rot[2] + rot[3]*rot[3];
                if (mag < 0.5f || mag > 1.5f) continue;
            }
            out_tr_off = poff; out_pos_off = v_off; return true;
        }
    }
    return false;
}

static bool TryResolveNameOffset(task_t t, u64 playerAddr, u64& out_off, char* out_str, size_t cap, u64 deadline_ms = 0) {
    if (!playerAddr || playerAddr < 0x100000000ULL) return false;
    for (u64 off = 0x20; off <= 0x300; off += 8) {
        if (deadline_ms && now_ms() > deadline_ms) return false;
        u64 strPtr = 0;
        if (!Rd(t, playerAddr + off, &strPtr, 8)) continue;
        if (strPtr < 0x100000000ULL || strPtr >= 0x10000000000ULL) continue;
        char tmp[32] = {0};
        if (!ReadCString(t, strPtr, tmp, sizeof(tmp))) continue;
        out_off = off;
        if (out_str && cap) {
            size_t n = strnlen(tmp, sizeof(tmp));
            if (n >= cap) n = cap - 1;
            memcpy(out_str, tmp, n);
            out_str[n] = 0;
        }
        return true;
    }
    return false;
}

static void ResolveNameOffsetForList(task_t t, const std::vector<u64>& playerAddrs, u64 deadline_ms = 0) {
    if (g_name_off.load() != 0) return;
    std::unordered_map<u64, int> votes;
    for (size_t i = 0; i < playerAddrs.size() && i < 3; ++i) {
        if (deadline_ms && now_ms() > deadline_ms) return;
        u64 off = 0;
        if (TryResolveNameOffset(t, playerAddrs[i], off, nullptr, 0, deadline_ms)) votes[off]++;
    }
    u64 bestOff = 0; int bestVotes = 0;
    for (auto& kv : votes) if (kv.second > bestVotes) { bestVotes = kv.second; bestOff = kv.first; }
    if (bestVotes >= 2) {
        g_name_off.store(bestOff);
        if (!g_name_scan_logged.exchange(true)) {
            char buf[128];
            snprintf(buf, sizeof(buf), "NAME OFF resolvido: 0x%llx (votos=%d)", (unsigned long long)bestOff, bestVotes);
            grLog(buf);
        }
    }
}

static bool ValidateList(task_t t, u64 listAddr, u64& out_tr_off, u64& out_pos_off, std::vector<u64>* out_players, u64 deadline_ms = 0) {
    if (!listAddr || listAddr < 0x100000000ULL) return false;
    u64 items = 0; u32 size = 0;
    if (!Rd(t, listAddr + 0x10, &items, 8) || items < 0x100000000ULL) return false;
    if (!Rd(t, listAddr + 0x18, &size, 4)) return false;
    if (size < 1 || size > 60) return false;

    u64 array_data = 0; u32 array_max = 0;
    if (!Rd(t, items + 0x10, &array_data, 8) || array_data < 0x100000000ULL) return false;
    if (!Rd(t, items + 0x18, &array_max, 4) || array_max < size) return false;

    int valid_count = 0; if (out_players) out_players->clear();
    for (u32 i = 0; i < std::min<u32>(size, 10); ++i) {
        if (deadline_ms && now_ms() > deadline_ms) return false;
        u64 p = 0; if (!Rd(t, array_data + 0x20 + i*8, &p, 8)) continue;
        if (out_players) out_players->push_back(p);
        u64 tr_off = 0, pos_off = 0;
        if (IsValidPlayer(t, p, tr_off, pos_off, deadline_ms)) { valid_count++; out_tr_off = tr_off; out_pos_off = pos_off; }
    }
    return valid_count >= 3;
}

static void SetOffsetsLocked(u64 tr_off, u64 pos_off) { std::lock_guard<std::mutex> lk(g_stateMu); g_transform_off = tr_off; g_position_off = pos_off; }

static u64 FindListFromMG(task_t t, u64 mg, u64 deadline_ms) {
    if (!mg) return 0;
    std::vector<u64> bases = { mg }; u64 matchObj = 0;
    if (Rd(t, mg + 0x90, &matchObj, 8) && matchObj > 0x100000000ULL) bases.push_back(matchObj);
    int budget_tick = 0;
    for (u64 base : bases) {
        for (u64 off = 0; off < 0x40000; off += 8) {
            if ((++budget_tick & 0x0F) == 0 && now_ms() > deadline_ms) {
                if (!g_budget_logged.exchange(true)) grLog("FindListFromMG: deadline hit, abortando scan");
                return 0;
            }
            u64 listAddr = 0; if (!Rd(t, base + off, &listAddr, 8) || listAddr < 0x100000000ULL) continue;
            u64 tr_off = 0, pos_off = 0; std::vector<u64> players;
            if (ValidateList(t, listAddr, tr_off, pos_off, &players, deadline_ms)) {
                SetOffsetsLocked(tr_off, pos_off);
                if (!players.empty()) ResolveNameOffsetForList(t, players, deadline_ms);
                if (!g_global_scan_logged.exchange(true)) {
                    char buf[256]; snprintf(buf, sizeof(buf), "LISTA ENCONTRADA (MG)! TransfOff=0x%llx | PosOff=0x%llx", (unsigned long long)tr_off, (unsigned long long)pos_off);
                    grLog(buf);
                }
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
    const size_t CHUNK_SIZE = 4 * 1024 * 1024; std::vector<uint8_t> buffer(CHUNK_SIZE);
    for (const auto& r : ranges) {
        if (r.size < 0x1000) continue;
        for (u64 off = 0; off < r.size; off += CHUNK_SIZE) {
            if (now_ms() > deadline_ms) { grLog("FindPlayerListGlobal: deadline hit, abortando"); return 0; }
            size_t to_read = (size_t)std::min<u64>(CHUNK_SIZE, r.size - off);
            if (!ReadRaw(t, r.base + off, buffer.data(), to_read)) continue;
            if (to_read < 0x20) continue;
            for (size_t i = 0; i + 0x20 <= to_read; i += 8) {
                if (now_ms() > deadline_ms) { grLog("FindPlayerListGlobal: deadline hit no chunk, abortando"); return 0; }
                u64 list_addr = r.base + off + i; u64 items = 0; u32 size = 0;
                memcpy(&items, buffer.data() + i + 0x10, 8);
                memcpy(&size,  buffer.data() + i + 0x18, 4);
                if (size < 1 || size > 60) continue;
                if (items < 0x100000000ULL || items >= 0x10000000000ULL) continue;
                u64 tr_off = 0, pos_off = 0; std::vector<u64> players;
                if (ValidateList(t, list_addr, tr_off, pos_off, &players, deadline_ms)) {
                    SetOffsetsLocked(tr_off, pos_off);
                    if (!players.empty()) ResolveNameOffsetForList(t, players, deadline_ms);
                    char buf[256]; snprintf(buf, sizeof(buf), "GLOBAL: Lista em 0x%llx (cnt=%u) | TransfOff=0x%llx | PosOff=0x%llx", (unsigned long long)list_addr, size, (unsigned long long)tr_off, (unsigned long long)pos_off);
                    grLog(buf);
                    return list_addr;
                }
            }
        }
    }
    grLog("FALHA: varredura global não encontrou lista");
    return 0;
}

static bool ReadVec3(task_t t, u64 addr, float& x, float& y, float& z) {
    float v[3]; if (!Rd(t, addr, v, sizeof(v))) return false; x = v[0]; y = v[1]; z = v[2]; return true;
}

static bool ReadRotation(task_t t, u64 addr, float& pitch, float& yaw, int* isQuatOut) {
    float v[4]; if (!Rd(t, addr, v, sizeof(v))) return false;
    float mag = v[0]*v[0] + v[1]*v[1] + v[2]*v[2] + v[3]*v[3];
    bool looksQuat = (mag > 0.9f && mag < 1.1f) && fabsf(v[0]) <= 1.01f && fabsf(v[1]) <= 1.01f && fabsf(v[2]) <= 1.01f && fabsf(v[3]) <= 1.01f && mag > 0.0f;
    if (looksQuat) {
        float x = v[0], y = v[1], z = v[2], w = v[3]; float inv = 1.0f / sqrtf(mag);
        x *= inv; y *= inv; z *= inv; w *= inv;
        const float R2D = 57.2957795f; float sinp = -2.0f * (y*z - w*x);
        if (sinp >  1.0f) sinp =  1.0f; if (sinp < -1.0f) sinp = -1.0f;
        pitch = asinf(sinp) * R2D; yaw = atan2f(2.0f * (w*y + x*z), 1.0f - 2.0f*(x*x + y*y)) * R2D;
        if (isQuatOut) *isQuatOut = 1; return true;
    }
    pitch = v[0]; yaw = v[1]; if (isQuatOut) *isQuatOut = 0; return true;
}

static bool ReadHealth(task_t t, u64 playerAddr, float& hpOut) {
    float hp = -1.0f;
    if (Rd(t, playerAddr + Offsets::Player_TeamModeID + 4, &hp, 4)) {
        if (hp >= 0.0f && hp <= 100.0f && !std::isnan(hp)) { hpOut = hp; return true; }
    }
    for (u64 alt : kHealthFallbackOffsets) {
        float cand = -1.0f; if (!Rd(t, playerAddr + alt, &cand, 4)) continue;
        if (cand >= 0.0f && cand <= 100.0f && !std::isnan(cand)) { hpOut = cand; return true; }
    }
    hpOut = -1.0f; return false;
}

static u64 PickLocalPlayer(task_t t, std::vector<PlayerRow>& rows) {
    u64 bestDeltaAddr = 0; float bestDelta = 0.5f;
    for (const auto& p : rows) {
        if (p.is_bot || !p.have_transform) continue;
        if (p.health <= 0.0f) continue;
        float aim[2] = {0.0f, 0.0f}; if (!Rd(t, p.address + Offsets::Player_CurrentAimRotation, aim, sizeof(aim))) continue;
        if (std::isnan(aim[0]) || std::isnan(aim[1])) continue;
        auto it = g_lastAimRot.find(p.address);
        if (it != g_lastAimRot.end()) {
            float dp = aim[0] - it->second.first; float dy = aim[1] - it->second.second;
            float delta = sqrtf(dp*dp + dy*dy);
            if (delta > bestDelta) { bestDelta = delta; bestDeltaAddr = p.address; }
        }
        g_lastAimRot[p.address] = {aim[0], aim[1]};
    }
    if (bestDeltaAddr) return bestDeltaAddr;
    for (const auto& p : rows) {
        if (p.is_bot || !p.have_transform) continue;
        if (p.health <= 0.0f) continue;
        float aim[2] = {0.0f, 0.0f}; if (Rd(t, p.address + Offsets::Player_CurrentAimRotation, aim, sizeof(aim))) {
            if (!std::isnan(aim[0]) && !std::isnan(aim[1]) && !(aim[0] == 0.0f && aim[1] == 0.0f)) return p.address;
        }
    }
    for (const auto& p : rows) {
        if (!p.is_bot && p.have_transform && p.health > 0.0f && (fabsf(p.x) > 0.1f || fabsf(p.y) > 0.1f || fabsf(p.z) > 0.1f)) return p.address;
    }
    return 0;
}

static int WalkPlayers(task_t t, u64 mg, u64& localOut, std::vector<PlayerRow>& out) {
    localOut = 0; out.clear();
    u64 listAddr = 0; u64 tr_off = 0, pos_off = 0;
    { std::lock_guard<std::mutex> lk(g_stateMu); listAddr = g_cached_list_addr; tr_off = g_transform_off; pos_off = g_position_off; }
    if (!listAddr) {
        bool should_try_list = false;
        {
            std::lock_guard<std::mutex> lk(g_list_attempt_mu);
            auto now = std::chrono::steady_clock::now();
            if (std::chrono::duration_cast<std::chrono::milliseconds>(now - g_last_list_attempt).count() >= 1000) {
                g_last_list_attempt = now; should_try_list = true;
            }
        }
        if (should_try_list) {
            u64 deadline = now_ms() + 200;
            listAddr = FindListFromMG(t, mg, deadline);
        }
        if (!listAddr) {
            bool should_scan = false;
            { std::lock_guard<std::mutex> lk(g_stateMu); auto now = std::chrono::steady_clock::now();
              if (std::chrono::duration_cast<std::chrono::seconds>(now - g_last_scan_time).count() >= 5) { g_last_scan_time = now; should_scan = true; } }
            if (should_scan) {
                u64 deadline = now_ms() + 1500;
                listAddr = FindPlayerListGlobal(t, deadline);
                if (listAddr) { std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = listAddr; }
            }
        } else { std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = listAddr; }
        if (!listAddr) return 0;
        { std::lock_guard<std::mutex> lk(g_stateMu); tr_off = g_transform_off; pos_off = g_position_off; }
    }
    u64 items = 0; u32 cnt  = 0;
    if (!Rd(t, listAddr + 0x10, &items, 8) || !items) { std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0; return 0; }
    if (!Rd(t, listAddr + 0x18, &cnt,  4) || cnt < 1 || cnt > 60) { std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0; return 0; }
    u64 array_data = 0;
    if (!Rd(t, items + 0x10, &array_data, 8) || array_data < 0x100000000ULL) {
        std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0; return 0;
    }

    out.reserve((size_t)cnt); int lastIsQuat = -1; int valid_count = 0; u64 name_off = g_name_off.load();
    for (u32 i = 0; i < cnt; ++i) {
        u64 p = 0;
        if (!Rd(t, array_data + 0x20 + (u64)i*8, &p, 8) || !p || p < 0x100000000ULL) continue;
        PlayerRow pr{}; pr.address = p;
        u64 tr = 0; if (!Rd(t, p + tr_off, &tr, 8) || !tr) continue; pr.transform = tr;
        if (!ReadVec3(t, tr + pos_off, pr.x, pr.y, pr.z)) continue;
        int isQuat = -1; if (!ReadRotation(t, tr + Offsets::Transform_Rotation, pr.pitch, pr.yaw, &isQuat)) continue;
        lastIsQuat = isQuat; pr.have_transform = true;
        int32_t team = 0, bot = 0;
        if (Rd(t, p + Offsets::Player_TeamModeID, &team, 4)) pr.team = team;
        if (Rd(t, p + Offsets::Player_IsClientBot, &bot,  4)) pr.is_bot = (bot != 0);
        ReadHealth(t, p, pr.health);
        if (name_off) { u64 namePtr = 0; if (Rd(t, p + name_off, &namePtr, 8)) { ReadCString(t, namePtr, pr.name, sizeof(pr.name)); } }
        out.push_back(pr); valid_count++;
    }

    if (valid_count > 0 && lastIsQuat >= 0 && !g_rotation_logged.load()) {
        if (g_rotation_logged.exchange(true) == false) { char buf[128]; snprintf(buf, sizeof(buf), "rotation format = %s", lastIsQuat ? "QUAT" : "EULER"); grLog(buf); }
    }

    {
        std::lock_guard<std::mutex> lk(g_stateMu);
        localOut = PickLocalPlayer(t, out);
        if (!g_local_logged.load()) {
            if (g_local_logged.exchange(true) == false) {
                char buf[256];
                if (localOut) {
                    snprintf(buf, sizeof(buf), "Jogadores: %d. Local Player: 0x%llx (P0 Pos %.1f,%.1f,%.1f | Rot %.1f,%.1f)", valid_count, (unsigned long long)localOut, out[0].x, out[0].y, out[0].z, out[0].pitch, out[0].yaw);
                } else {
                    snprintf(buf, sizeof(buf), "Jogadores: %d. ALERTA: Local Player NAO ACHADO.", valid_count);
                }
                grLog(buf);
            }
        }
    }
    return (int)out.size();
}

static void VecToAngles(float dx, float dy, float dz, float& pitch, float& yaw) {
    const float R2D = 57.2957795f; float horiz = sqrtf(dx*dx + dz*dz);
    yaw   = atan2f(dx, dz)  * R2D; pitch = atan2f(-dy, horiz) * R2D;
}
static inline float NormalizeDelta180(float d) { while (d > 180.0f) d -= 360.0f; while (d < -180.0f) d += 360.0f; return d; }
static float AngleDist(float p1, float y1, float p2, float y2) { float dp = NormalizeDelta180(p1 - p2); float dy = NormalizeDelta180(y1 - y2); return sqrtf(dp*dp + dy*dy); }

static bool W2S(float wx, float wy, float wz, float cx, float cy, float cz, float pitch, float yaw, float sw, float sh, float& ox, float& oy) {
    const float PI = 3.14159265f; float yr = yaw * PI / 180.0f; float pr = pitch * PI / 180.0f;
    float dx = wx - cx, dy = wy - cy, dz = wz - cz; float cyaw = cosf(yr), syaw = sinf(yr);
    float cp = cosf(pr), sp = sinf(pr); float x1 = cyaw*dx + syaw*dz; float z1 = -syaw*dx + cyaw*dz;
    float y2 = cp*dy - sp*z1; float z2 = sp*dy + cp*z1; if (z2 <= 0.1f) return false;
    const float FOV_Y = 60.0f * PI / 180.0f; float focal = (sh * 0.5f) / tanf(FOV_Y * 0.5f);
    ox = sw * 0.5f + (x1 / z2) * focal; oy = sh * 0.5f - (y2 / z2) * focal; return true;
}

GameReader& GameReader::Instance() { static GameReader g; return g; }
GameReader::~GameReader() { Stop(); InvalidateTask(); }
void GameReader::SetConfig(const FFConfig& c) { std::lock_guard<std::mutex> lk(mu_); cfg_ = c; }
FFConfig GameReader::GetConfig() const { std::lock_guard<std::mutex> lk(mu_); return cfg_; }
std::vector<FFEntity> GameReader::GetSnapshot() const { std::lock_guard<std::mutex> lk(mu_); return entities_; }
uint64_t GameReader::MatchGameAddr() const { return mg_.load(); }
int      GameReader::PlayerCount()  const { return count_.load(); }
bool     GameReader::HaveTaskPort() const { return taskOk_.load(); }

void GameReader::Start() { if (running_.exchange(true)) return; loopThread_ = std::thread([this]{ LoopThread(); }); aimbotThread_ = std::thread([this]{ AimbotThread(); }); }
void GameReader::Stop() { running_.store(false); if (loopThread_.joinable()) loopThread_.join(); if (aimbotThread_.joinable()) aimbotThread_.join(); }

void GameReader::LoopThread() {
    float screenW = 0, screenH = 0; int failStreak = 0;
    while (running_.load()) {
        task_t t = T();
        if (!t) { taskOk_.store(false); { std::lock_guard<std::mutex> lk(mu_); entities_.clear(); count_.store(0); } AttachTask(); std::this_thread::sleep_for(std::chrono::milliseconds(500)); continue; }
        taskOk_.store(true);
        u64 mg = mg_.load();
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
                ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue;
            }
            u64 budget_ms = (g_mg_attempts == 0) ? 45000ULL : 5000ULL;
            u64 deadline = now_ms() + budget_ms;
            g_mg_attempts++;
            u64 gf = 0;
            mg = ResolveMatchGame(t, gf, deadline);
            mg_.store(mg); gf_.store(gf);
            { std::lock_guard<std::mutex> lk(g_mg_resolve_mu); g_last_mg_resolve = std::chrono::steady_clock::now(); }
            if (mg) {
                g_mg_fail_streak = 0; failStreak = 0;
                if (!g_mg_logged.load()) {
                    if (g_mg_logged.exchange(true) == false) {
                        char buf[128];
                        snprintf(buf, sizeof(buf), "MatchGame resolvido em 0x%llx (attempt=%d)", (unsigned long long)mg, g_mg_attempts);
                        grLog(buf);
                    }
                }
            } else {
                g_mg_fail_streak++;
                if (g_mg_fail_streak == kMgFailBackoffAfter) {
                    char bbuf[128];
                    snprintf(bbuf, sizeof(bbuf), "Backoff: %d falhas consecutivas, cooldown 5s -> 30s", kMgFailBackoffAfter);
                    grLog(bbuf);
                }
                if (++failStreak > 60) {
                    taskOk_.store(false); InvalidateTask(); failStreak = 0; AttachTask();
                    std::lock_guard<std::mutex> lk(mu_); entities_.clear(); count_.store(0);
                }
            }
        }
        if (mg) {
            u64 local = 0; std::vector<PlayerRow> rows; int n = WalkPlayers(t, mg, local, rows);
            if (n == 0) {
                g_mg_bad_attempts++;
                if (g_mg_bad_attempts >= kMgBadThreshold) {
                    char buf[128];
                    snprintf(buf, sizeof(buf), "MG guard: %d ciclos sem jogadores, invalidando mg=0x%llx", g_mg_bad_attempts, (unsigned long long)mg);
                    grLog(buf);
                    mg_.store(0); g_mg_bad_attempts = 0;
                    std::lock_guard<std::mutex> lk(g_stateMu); g_cached_list_addr = 0;
                }
            } else g_mg_bad_attempts = 0;

            local_.store(local); count_.store(n);
            oll_screen_size(screenW, screenH); if (screenW < 1 || screenH < 1) { screenW = 390; screenH = 844; }
            std::vector<FFEntity> ents; const PlayerRow* localRow = nullptr;
            for (const auto& r : rows) { if (r.address == local) { localRow = &r; break; } }
            for (const auto& r : rows) {
                if (r.address == local || !r.have_transform) continue;
                FFEntity e{}; e.address = r.address; e.health = r.health; e.team = r.team;
                float fx, fy, hx, hy;
                bool fok = localRow && W2S(r.x, r.y, r.z, localRow->x, localRow->y, localRow->z, localRow->pitch, localRow->yaw, screenW, screenH, fx, fy);
                bool hok = localRow && W2S(r.x, r.y + 1.6f, r.z, localRow->x, localRow->y, localRow->z, localRow->pitch, localRow->yaw, screenW, screenH, hx, hy);
                if (!fok || !hok || hx < -100 || hx > screenW + 100 || fy < -100 || hy > screenH + 100) continue;
                e.screen_x = fx; e.screen_y = fy; e.head_x = hx; e.head_y = hy; e.visible = true;
                if (localRow) { float dx = r.x - localRow->x, dy = r.y - localRow->y, dz = r.z - localRow->z; e.distance = sqrtf(dx*dx + dy*dy + dz*dz); } else e.distance = -1.0f;
                if (r.name[0]) { strncpy(e.name, r.name, sizeof(e.name) - 1); e.name[sizeof(e.name) - 1] = 0; } else { e.name[0] = 0; }
                ents.push_back(e);
            }
            { std::lock_guard<std::mutex> lk(mu_); entities_ = std::move(ents); }
        } else { std::lock_guard<std::mutex> lk(mu_); entities_.clear(); count_.store(0); }
        ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(16));
    }
}

void GameReader::AimbotThread() {
    while (running_.load()) {
        task_t t = T();
        if (!t) { std::this_thread::sleep_for(std::chrono::milliseconds(200)); continue; }
        FFConfig cfg = GetConfig(); u64 local = local_.load();
        if (!cfg.aimbot || !local) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(50)); continue; }
        u64 mg = mg_.load(); if (!mg) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue; }
        u64 localOut = 0; std::vector<PlayerRow> rows;
        if (WalkPlayers(t, mg, localOut, rows) <= 0 || localOut != local) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue; }
        const PlayerRow* lp = nullptr; for (const auto& r : rows) if (r.address == local) { lp = &r; break; }
        if (!lp || !lp->have_transform) { ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(50)); continue; }
        float bestAng = cfg.aimbot_fov; u64 bestP = 0; float bestPitch = 0, bestYaw = 0;
        for (const auto& r : rows) {
            if (r.address == local || r.is_bot || r.team == lp->team || !r.have_transform) continue;
            if (r.health <= 0.0f) continue;
            float dx = r.x - lp->x; float dy = (r.y + 1.5f) - lp->y; float dz = r.z - lp->z;
            float tp, ty; VecToAngles(dx, dy, dz, tp, ty); float ad = AngleDist(lp->pitch, lp->yaw, tp, ty);
            if (ad < bestAng) { bestAng = ad; bestP = r.address; bestPitch = tp; bestYaw = ty; }
        }
        if (bestP) {
            u64 aimAddr = local + Offsets::Player_CurrentAimRotation; float cur[2] = { lp->pitch, lp->yaw }; Rd(t, aimAddr, cur, sizeof(cur));
            float s = cfg.aimbot_smooth < 1.0f ? 1.0f : cfg.aimbot_smooth;
            float np = NormalizeDelta180(NormalizeDelta180(bestPitch - cur[0]) / s + cur[0]);
            float ny = NormalizeDelta180(NormalizeDelta180(bestYaw   - cur[1]) / s + cur[1]);
            float out[2] = { np, ny }; Wr(t, aimAddr, out, sizeof(out));
        }
        ReleaseTask(t); std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
}
} // namespace oll