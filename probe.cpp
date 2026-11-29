// probe.cpp — FFExternal V15.3.3
#include "hack.hpp"
#include <thread>
#include <chrono>

void ProbeThread() {
    while (true) {
        if (GetTaskPort() != MACH_PORT_NULL) {
            std::lock_guard<std::mutex> lk(g_PlayerMutex);
            if (!g_PlayerList.empty()) {
                // Log de HP, UID, team
            }
        }
        std::this_thread::sleep_for(std::chrono::seconds(2));
    }
}
