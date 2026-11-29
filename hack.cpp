// hack.cpp — FFExternal V15.3.5
#include "hack.hpp"
#include <mach/mach.h>
#include <thread>
#include <chrono>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/sysctl.h>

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

// Path do log: $HOME/Documents/ff_log.txt (getenv funciona no sandbox iOS)
static std::string GetLogPath() {
    const char *home = getenv("HOME");
    if (!home) home = "/var/mobile";
    std::string p = home;
    p += "/Documents/ff_log.txt";
    return p;
}

void HackLoop() {
    std::string logPath = GetLogPath();
    FILE *logFile = fopen(logPath.c_str(), "a");
    SetLogFile(logFile);

    Log("[*] HackLoop iniciado. Log em: %s\n", logPath.c_str());
    Log("[*] Procurando FreeFire...\n");

    while (true) {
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
        }

        std::this_thread::sleep_for(std::chrono::milliseconds(500));
    }
}

void StartHackThreads() {
    std::thread(HackLoop).detach();
    std::thread(AimbotThread).detach();
    std::thread(EspThread).detach();
    std::thread(ProbeThread).detach();
}

void StopHackThreads() {}
