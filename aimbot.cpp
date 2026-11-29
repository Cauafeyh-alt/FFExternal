// aimbot.cpp — FFExternal V15.3.3
#include "hack.hpp"
#include <cmath>
#include <thread>
#include <chrono>

void AimbotThread() {
    while (true) {
        Config cfg = GetConfig();
        if (cfg.aimbot) {
            std::lock_guard<std::mutex> lk(g_PlayerMutex);
            for (const auto& p : g_PlayerList) {
                if (!p.is_bot && p.health > 0) {
                    // TODO: calcular pitch/yaw e escrever no Player_CurrentAimRotation
                }
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
}
