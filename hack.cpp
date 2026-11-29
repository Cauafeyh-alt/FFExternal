// File: hack.cpp
#include "hack.hpp"
#include "offset.hpp"
#include <mach/mach.h>
#include <cmath>
#include <thread>
#include <chrono>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/sysctl.h>

std::atomic<bool> g_stopThreads{false};

std::atomic<uint64_t> g_localPlayerAddr{0};
std::mutex   g_CamMutex;
CameraState  g_CameraState = {};

std::atomic<float> g_ScreenW{390.0f};
std::atomic<float> g_ScreenH{844.0f};

static Config g_ConfigInternal;
static std::mutex g_CfgMutex;

Config GetConfig() { std::lock_guard<std::mutex> lk(g_CfgMutex); return g_ConfigInternal; }
void   UpdateConfig(const Config& cfg) { std::lock_guard<std::mutex> lk(g_CfgMutex); g_ConfigInternal = cfg; }

static pid_t FindFreeFirePID() {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) < 0) { free(procs); return -1; }
    size_t count = size / sizeof(struct kinfo_proc);
    pid_t pid = -1;
    for (size_t i = 0; i < count; i++) {
        if (strstr(procs[i].kp_proc.p_comm, "FreeFire") != NULL) {
            pid = procs[i].kp_proc.p_pid;
            break;
        }
    }
    free(procs);
    return pid;
}

static task_t GetTaskPortForPID(pid_t pid) {
    task_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS) return MACH_PORT_NULL;
    return task;
}

static std::string GetLogPath() {
    const char *home = getenv("HOME");
    if (!home) home = "/var/mobile";
    std::string p = home;
    p += "/Documents/ff_log.txt";
    return p;
}

static bool ReadU64(uint64_t addr, uint64_t& v) { return ReadMemory(addr, &v, 8); }
static bool ReadI32(uint64_t addr, int32_t& v) { return ReadMemory(addr, &v, 4); }
static bool ReadF32(uint64_t addr, float& v) { return ReadMemory(addr, &v, 4); }
static bool ReadVec3(uint64_t addr, float& x, float& y, float& z) {
    float v[3];
    if (!ReadMemory(addr, v, sizeof(v))) return false;
    x = v[0]; y = v[1]; z = v[2];
    return true;
}

static bool ReadTransformPosition(uint64_t transformAddr, float& x, float& y, float& z) {
    if (!transformAddr) return false;
    return ReadVec3(transformAddr + Offsets::Transform_Position, x, y, z);
}

static bool ReadTransformEuler(uint64_t transformAddr, float& pitch, float& yaw) {
    if (!transformAddr) return false;
    float e[3];
    if (!ReadMemory(transformAddr + Offsets::Transform_Rotation, e, sizeof(e))) return false;
    pitch = e[0];
    yaw   = e[1];
    return true;
}

static bool LooksLikePlayerList(uint64_t listAddr, uint64_t& firstPlayerOut, int& countOut) {
    firstPlayerOut = 0;
    countOut = 0;
    if (!listAddr || listAddr < 0x100000000ULL) return false;

    uint64_t data = 0, cnt = 0;
    if (!ReadU64(listAddr + Offsets::List_Data, data) || !data) return false;
    if (!ReadU64(listAddr + Offsets::List_Count, cnt)) return false;
    if (cnt < 1 || cnt > 512) return false;
    if (data < 0x100000000ULL) return false;

    uint64_t first = 0;
    if (!ReadU64(data, first) || !first || first < 0x100000000ULL) return false;

    int32_t botFlag = -1;
    if (!ReadI32(first + Offsets::Player_IsClientBot, botFlag)) return false;
    if (botFlag != 0 && botFlag != 1) return false;

    firstPlayerOut = first;
    countOut = (int)cnt;
    return true;
}

static uint64_t FindJMFromMatchGame(uint64_t mg) {
    if (!mg) return 0;
    for (uint64_t off = Offsets::JM_Candidate_Min;
         off <= Offsets::JM_Candidate_Max;
         off += Offsets::JM_Candidate_Step) {
        uint64_t candidate = 0;
        if (!ReadU64(mg + off, candidate) || !candidate || candidate < 0x100000000ULL) continue;

        for (uint64_t listOff : { (uint64_t)Offsets::JM_PlayerList,
                                  (uint64_t)Offsets::JM_PlayerList2 }) {
            uint64_t listAddr = 0;
            if (!ReadU64(candidate + listOff, listAddr) || !listAddr) continue;
            uint64_t first = 0;
            int count = 0;
            if (LooksLikePlayerList(listAddr, first, count)) {
                Log("[WALK] JM candidato: mg+0x%llx=0x%llx list+0x%llx first=0x%llx cnt=%d\n",
                    (unsigned long long)off, (unsigned long long)candidate,
                    (unsigned long long)listOff, (unsigned long long)first, count);
                return listAddr;
            }
        }
    }
    return 0;
}

int WalkPlayerList() {
    uint64_t mg = GetCachedMatchGame();
    if (!mg) { std::lock_guard<std::mutex> lk(g_PlayerMutex); g_PlayerList.clear(); return 0; }

    uint64_t listAddr = FindJMFromMatchGame(mg);
    if (!listAddr) {
        std::lock_guard<std::mutex> lk(g_PlayerMutex);
        g_PlayerList.clear();
        return 0;
    }

    uint64_t data = 0, cnt = 0;
    if (!ReadU64(listAddr + Offsets::List_Data, data) || !data) return 0;
    if (!ReadU64(listAddr + Offsets::List_Count, cnt) || cnt < 1 || cnt > 512) return 0;

    std::vector<PlayerData> players;
    players.reserve((size_t)cnt);

    for (uint64_t i = 0; i < cnt; ++i) {
        uint64_t pAddr = 0;
        if (!ReadU64(data + i * 8, pAddr) || !pAddr) continue;

        PlayerData p{};
        p.address = pAddr;

        uint64_t transform = 0;
        if (ReadU64(pAddr + Offsets::Player_MainCameraTransform, transform)) {
            p.transform = transform;
            ReadTransformPosition(transform, p.x, p.y, p.z);
            ReadTransformEuler(transform, p.pitch, p.yaw);
        }

        int32_t team = 0;
        if (ReadI32(pAddr + Offsets::Player_TeamModeID, team)) p.team = team;

        int32_t bot = 0;
        if (ReadI32(pAddr + Offsets::Player_IsClientBot, bot)) p.is_bot = (bot != 0);

        float hp = -1.0f;
        ReadF32(pAddr + Offsets::Player_TeamModeID + 4, hp);
        p.health = hp;

        players.push_back(p);
    }

    uint64_t local = 0;
    float bestDist = 1e18f;
    for (const auto& p : players) {
        if (p.is_bot || !p.transform) continue;
        float tx, ty, tz;
        if (!ReadTransformPosition(p.transform, tx, ty, tz)) continue;
        float dx = p.x - tx, dy = p.y - ty, dz = p.z - tz;
        float d = dx*dx + dy*dy + dz*dz;
        if (d < bestDist) { bestDist = d; local = p.address; }
    }
    if (!local) {
        for (const auto& p : players) if (!p.is_bot) { local = p.address; break; }
    }
    g_localPlayerAddr.store(local);

    {
        std::lock_guard<std::mutex> lk(g_CamMutex);
        g_CameraState.valid = false;
        for (const auto& p : players) {
            if (p.address == local && p.transform) {
                g_CameraState.x = p.x;
                g_CameraState.y = p.y;
                g_CameraState.z = p.z;
                g_CameraState.pitch = p.pitch;
                g_CameraState.yaw   = p.yaw;
                g_CameraState.valid = true;
                break;
            }
        }
    }

    {
        std::lock_guard<std::mutex> lk(g_PlayerMutex);
        g_PlayerList = std::move(players);
    }
    g_DebugInfo.playerList = data;
    return (int)cnt;
}

bool WorldToScreen(float wx, float wy, float wz,
                   float screenW, float screenH,
                   float& outX, float& outY) {
    CameraState cam;
    { std::lock_guard<std::mutex> lk(g_CamMutex); cam = g_CameraState; }
    if (!cam.valid) return false;

    const float PI = 3.14159265f;
    float yawRad   = cam.yaw   * PI / 180.0f;
    float pitchRad = cam.pitch * PI / 180.0f;

    float dx = wx - cam.x;
    float dy = wy - cam.y;
    float dz = wz - cam.z;

    float cy = cosf(yawRad),   sy = sinf(yawRad);
    float cp = cosf(pitchRad), sp = sinf(pitchRad);

    float x1 =  cy * dx + sy * dz;
    float z1 = -sy * dx + cy * dz;

    float y2 =  cp * dy - sp * z1;
    float z2 =  sp * dy + cp * z1;

    if (z2 <= 0.1f) return false;

    const float FOV_Y_DEG = 60.0f;
    float fovY = FOV_Y_DEG * PI / 180.0f;
    float focal = (screenH * 0.5f) / tanf(fovY * 0.5f);

    outX = screenW * 0.5f + (x1 / z2) * focal;
    outY = screenH * 0.5f - (y2 / z2) * focal;
    return true;
}

static void HackLoop() {
    std::string logPath = GetLogPath();
    FILE *logFile = fopen(logPath.c_str(), "a");
    SetLogFile(logFile);

    Log("[*] HackLoop iniciado. Log em: %s\n", logPath.c_str());
    Log("[*] Procurando FreeFire...\n");

    while (!g_stopThreads.load()) {
        if (GetTaskPort() == MACH_PORT_NULL) {
            pid_t pid = FindFreeFirePID();
            if (pid != -1) {
                Log("[+] FreeFire encontrado PID: %d\n", pid);
                task_t task = GetTaskPortForPID(pid);
                if (task != MACH_PORT_NULL) {
                    SetTaskPort(task);
                    Log("[+] task_for_pid: task=0x%x\n", (unsigned)task);
                    InvalidateReadableRangesCache();
                } else {
                    Log("[-] task_for_pid falhou (MACH_PORT_NULL). TrollStore instalou?\n");
                }
            }
        }

        if (GetTaskPort() != MACH_PORT_NULL) {
            if (!RevalidateMatchGame()) FindStaticMatchGame();
            g_DebugInfo.matchGame = GetCachedMatchGame();

            if (g_DebugInfo.matchGame) {
                int n = WalkPlayerList();
                CameraState cam;
                { std::lock_guard<std::mutex> lk(g_CamMutex); cam = g_CameraState; }
                if (n > 0) {
                    Log("[WALK] players=%d local=0x%llx cam.valid=%d\n",
                        n, (unsigned long long)g_localPlayerAddr.load(), (int)cam.valid);
                }
            }
        }

        std::this_thread::sleep_for(std::chrono::milliseconds(300));
    }
    Log("[*] HackLoop encerrando\n");
}

void StartHackThreads() {
    g_stopThreads.store(false);
    std::thread(HackLoop).detach();
    std::thread(AimbotThread).detach();
    std::thread(EspThread).detach();
    std::thread(ProbeThread).detach();
}

void StopHackThreads() {
    g_stopThreads.store(true);
    std::this_thread::sleep_for(std::chrono::milliseconds(250));
    Log("[*] Threads paradas\n");
}
