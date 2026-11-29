// File: hack.hpp
#pragma once

#include <mach/mach.h>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <vector>
#include <string>
#include <thread>

typedef uint64_t mach_vm_address_t;
typedef uint64_t mach_vm_size_t;

extern "C" {
kern_return_t mach_vm_read_overwrite(vm_map_read_t target_task,
                                     mach_vm_address_t address,
                                     mach_vm_size_t size,
                                     mach_vm_address_t data,
                                     mach_vm_size_t *outsize);
kern_return_t mach_vm_write(vm_map_t target_task,
                            mach_vm_address_t address,
                            vm_offset_t data,
                            mach_msg_type_number_t dataCnt);
kern_return_t mach_vm_region(vm_map_read_t target_task,
                             mach_vm_address_t *address,
                             mach_vm_size_t *size,
                             vm_region_flavor_t flavor,
                             vm_region_info_t info,
                             mach_msg_type_number_t *infoCnt,
                             mach_port_t *object_name);
}

// ---------------------------------------------------------------------------
// Memory
// ---------------------------------------------------------------------------
void   SetTaskPort(task_t t);
task_t GetTaskPort();
bool   ReadMemory(uint64_t addr, void* buf, size_t size);
bool   WriteMemory(uint64_t addr, const void* buf, size_t size);
uint64_t SafeAdd(uint64_t a, uint64_t b);
uint64_t SafeSub(uint64_t a, uint64_t b);
uint64_t SafeMul(uint64_t a, uint64_t b);

struct ReadableRange {
    uint64_t base, size;
    int prot;
    bool readable, writable, executable;
};
void InvalidateReadableRangesCache();

extern std::atomic<uint64_t> g_unityBase;
extern std::atomic<uint64_t> g_gameFacade;
extern std::atomic<uint64_t> g_matchGame;

bool     FindUnityBase(uint64_t& outBase);
uint64_t FindStaticMatchGame();
bool     RevalidateMatchGame();
uint64_t GetCachedMatchGame();
uint64_t GetCachedGameFacade();
uint64_t GetCachedUnityBase();

void SetLogFile(FILE* f);
void Log(const char* fmt, ...);

// ---------------------------------------------------------------------------
// UI Config
// ---------------------------------------------------------------------------
struct Config {
    bool aimbot = false;
    bool esp_box = false;
    bool esp_line = false;
    bool esp_health = false;
    bool esp_name = false;
    float aimbot_fov = 150.0f;
    float aimbot_smooth = 2.0f;
};
Config GetConfig();
void UpdateConfig(const Config& cfg);

// ---------------------------------------------------------------------------
// ESP State
// ---------------------------------------------------------------------------
struct EspEntity {
    uint64_t address;
    float screen_x, screen_y;
    float head_x, head_y;
    float distance;
    float health;
    int team;
    char name[32];
    bool is_visible;
};
extern std::mutex g_EspMutex;
extern std::vector<EspEntity> g_EspEntities;

// ---------------------------------------------------------------------------
// Player State
// ---------------------------------------------------------------------------
struct PlayerData {
    uint64_t address;
    uint64_t transform;
    float x, y, z;
    float pitch, yaw;
    float health;
    int team;
    bool is_bot;
};
extern std::mutex g_PlayerMutex;
extern std::vector<PlayerData> g_PlayerList;

extern std::atomic<uint64_t> g_localPlayerAddr;

struct CameraState {
    float x, y, z;
    float pitch, yaw;
    bool  valid;
};
extern std::mutex g_CamMutex;
extern CameraState g_CameraState;

// Bounds de tela, escritos por main.mm, lidos por esp.cpp
extern std::atomic<float> g_ScreenW;
extern std::atomic<float> g_ScreenH;

// ---------------------------------------------------------------------------
// Player-list walk
// ---------------------------------------------------------------------------
int WalkPlayerList();

bool WorldToScreen(float wx, float wy, float wz,
                   float screenW, float screenH,
                   float& outX, float& outY);

// ---------------------------------------------------------------------------
// Debug Info
// ---------------------------------------------------------------------------
struct DebugInfo {
    uint64_t matchGame;
    uint64_t playerList;
    int playerCount;
    float fps;
    char status[64];
};
extern DebugInfo g_DebugInfo;

// ---------------------------------------------------------------------------
// Threads
// ---------------------------------------------------------------------------
extern std::atomic<bool> g_stopThreads;

void StartHackThreads();
void StopHackThreads();
void AimbotThread();
void EspThread();
void ProbeThread();
