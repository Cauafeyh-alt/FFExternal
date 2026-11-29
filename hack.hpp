// hack.hpp — adicione essas declarações se não estiverem lá
#pragma once
#include <mach/mach.h>
#include <atomic>
#include <cstdint>
#include <cstdio>

// task port
void  SetTaskPort(task_t t);
task_t GetTaskPort();

// globals (extern — Memory.cpp define)
extern std::atomic<uint64_t> g_unityBase;
extern std::atomic<uint64_t> g_gameFacade;
extern std::atomic<uint64_t> g_matchGame;

// raw read/write
bool ReadMemory (uint64_t addr, void* buf, size_t size);
bool WriteMemory(uint64_t addr, const void* buf, size_t size);

// safe math
uint64_t SafeAdd(uint64_t a, uint64_t b);
uint64_t SafeSub(uint64_t a, uint64_t b);
uint64_t SafeMul(uint64_t a, uint64_t b);

// ranges
struct ReadableRange {
    uint64_t base, size;
    int prot;
    bool readable, writable, executable;
};
void InvalidateReadableRangesCache();

// resolver
bool     FindUnityBase(uint64_t& outBase);
uint64_t FindStaticMatchGame();
bool     RevalidateMatchGame();
uint64_t GetCachedMatchGame();
uint64_t GetCachedGameFacade();
uint64_t GetCachedUnityBase();

// log (opcional — se o hack.cpp não setar, fallback stderr)
void SetLogFile(FILE* f);
