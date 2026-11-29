// esp.cpp — FFExternal V15.3.3
#include "hack.hpp"
#include <cmath>
#include <thread>
#include <chrono>
#include <cstring>

void EspThread() {
    while (true) {
        uint64_t mg = GetCachedMatchGame();
        if (mg) {
            std::vector<EspEntity> localEntities;
            {
                std::lock_guard<std::mutex> lk(g_PlayerMutex);
                for (const auto& p : g_PlayerList) {
                    if (p.health <= 0) continue;
                    EspEntity e{};
                    e.address = p.address;
                    e.health = p.health;
                    e.team = p.team;
                    e.is_visible = true;
                    e.head_x = 100; e.head_y = 100; // Stub: tela
                    e.screen_x = 200; e.screen_y = 300;
                    snprintf(e.name, sizeof(e.name), "Player_%llx", p.address);
                    localEntities.push_back(e);
                }
            }
            {
                std::lock_guard<std::mutex> lk(g_EspMutex);
                g_EspEntities = localEntities;
            }
            g_DebugInfo.playerCount = (int)localEntities.size();
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(16)); // ~60fps
    }
}
