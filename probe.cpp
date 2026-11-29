// File: probe.cpp
#include "hack.hpp"
#include "offset.hpp"
#include <thread>
#include <chrono>

void ProbeThread() {
    while (!g_stopThreads.load()) {
        if (GetTaskPort() != MACH_PORT_NULL) {
            uint64_t local = g_localPlayerAddr.load();
            size_t n = 0;
            {
                std::lock_guard<std::mutex> lk(g_PlayerMutex);
                n = g_PlayerList.size();
                if (n > 0) {
                    Log("[PROBE] players=%zu local=0x%llx\n",
                        n, (unsigned long long)local);
                    for (const auto& p : g_PlayerList) {
                        Log("  addr=0x%llx bot=%d team=%d hp=%.1f pos=(%.1f,%.1f,%.1f) pitch=%.1f yaw=%.1f\n",
                            (unsigned long long)p.address,
                            (int)p.is_bot, p.team, p.health,
                            p.x, p.y, p.z, p.pitch, p.yaw);
                    }
                }
            }
        }
        std::this_thread::sleep_for(std::chrono::seconds(2));
    }
}
