// File: esp.cpp
#include "hack.hpp"
#include "offset.hpp"
#include <cmath>
#include <thread>
#include <chrono>
#include <cstring>
#include <cstdio>

static constexpr float PLAYER_HEAD_WU = 1.6f;

void EspThread() {
    while (!g_stopThreads.load()) {
        uint64_t mg = GetCachedMatchGame();
        if (mg) {
            const float SCREEN_W = g_ScreenW.load();
            const float SCREEN_H = g_ScreenH.load();

            std::vector<EspEntity> localEntities;
            uint64_t local = g_localPlayerAddr.load();

            CameraState cam;
            { std::lock_guard<std::mutex> lk(g_CamMutex); cam = g_CameraState; }

            std::vector<PlayerData> snapshot;
            {
                std::lock_guard<std::mutex> lk(g_PlayerMutex);
                snapshot = g_PlayerList;
            }

            for (const auto& p : snapshot) {
                if (p.address == local) continue;
                if (p.health <= 0.0f) continue;
                if (!p.transform) continue;

                EspEntity e{};
                e.address = p.address;
                e.health = p.health;
                e.team = p.team;
                e.is_visible = false;

                float footX, footY, headX, headY;
                bool footOk = WorldToScreen(p.x, p.y,                    p.z, SCREEN_W, SCREEN_H, footX, footY);
                bool headOk = WorldToScreen(p.x, p.y + PLAYER_HEAD_WU, p.z, SCREEN_W, SCREEN_H, headX, headY);

                if (!footOk || !headOk) continue;
                if (headX < -100 || headX > SCREEN_W + 100) continue;
                if (footY < -100 || headY > SCREEN_H + 100) continue;

                e.screen_x = footX;
                e.screen_y = footY;
                e.head_x   = headX;
                e.head_y   = headY;
                e.is_visible = true;

                if (cam.valid) {
                    float dx = p.x - cam.x;
                    float dy = p.y - cam.y;
                    float dz = p.z - cam.z;
                    e.distance = sqrtf(dx*dx + dy*dy + dz*dz);
                } else {
                    e.distance = -1.0f;
                }

                snprintf(e.name, sizeof(e.name), "P_%llx",
                         (unsigned long long)(p.address & 0xFFFF));

                localEntities.push_back(e);
            }

            size_t entityCount = 0;
            {
                std::lock_guard<std::mutex> lk(g_EspMutex);
                g_EspEntities = std::move(localEntities);
                entityCount = g_EspEntities.size();
            }
            g_DebugInfo.playerCount = (int)entityCount;
        } else {
            std::lock_guard<std::mutex> lk(g_EspMutex);
            g_EspEntities.clear();
            g_DebugInfo.playerCount = 0;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(16));
    }
}
