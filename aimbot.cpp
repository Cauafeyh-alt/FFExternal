// File: aimbot.cpp
#include "hack.hpp"
#include "offset.hpp"
#include <cmath>
#include <thread>
#include <chrono>

static constexpr float RAD2DEG = 57.2957795f;

static inline void VecToAngles(float dx, float dy, float dz, float& pitch, float& yaw) {
    float horiz = sqrtf(dx*dx + dz*dz);
    yaw   = atan2f(dx, dz) * RAD2DEG;
    pitch = atan2f(-dy, horiz) * RAD2DEG;
}

static inline float AngleDist(float p1, float y1, float p2, float y2) {
    float dp = p1 - p2;
    float dy = y1 - y2;
    return sqrtf(dp*dp + dy*dy);
}

void AimbotThread() {
    while (!g_stopThreads.load()) {
        Config cfg = GetConfig();
        uint64_t local = g_localPlayerAddr.load();

        if (cfg.aimbot && local) {
            float lx = 0, ly = 0, lz = 0, lpitch = 0, lyaw = 0;
            uint64_t ltransform = 0;
            bool ok = false;
            {
                std::lock_guard<std::mutex> lk(g_PlayerMutex);
                for (const auto& p : g_PlayerList) {
                    if (p.address == local) {
                        lx = p.x; ly = p.y; lz = p.z;
                        lpitch = p.pitch; lyaw = p.yaw;
                        ltransform = p.transform;
                        ok = p.transform != 0;
                        break;
                    }
                }
            }

            if (ok && ltransform) {
                float bestAngle = cfg.aimbot_fov;
                uint64_t bestPlayer = 0;
                float bestPitch = 0, bestYaw = 0;

                std::lock_guard<std::mutex> lk(g_PlayerMutex);
                for (const auto& p : g_PlayerList) {
                    if (p.address == local) continue;
                    if (p.is_bot) continue;
                    if (p.health <= 0.0f) continue;
                    if (!p.transform) continue;

                    float tx = p.x;
                    float ty = p.y + 1.5f;
                    float tz = p.z;

                    float dx = tx - lx;
                    float dy = ty - ly;
                    float dz = tz - lz;

                    float tpitch, tyaw;
                    VecToAngles(dx, dy, dz, tpitch, tyaw);

                    float ad = AngleDist(lpitch, lyaw, tpitch, tyaw);
                    if (ad < bestAngle) {
                        bestAngle = ad;
                        bestPlayer = p.address;
                        bestPitch = tpitch;
                        bestYaw   = tyaw;
                    }
                }

                if (bestPlayer) {
                    uint64_t aimAddr = local + Offsets::Player_CurrentAimRotation;
                    float curAim[2] = { lpitch, lyaw };
                    ReadMemory(aimAddr, curAim, sizeof(curAim));

                    float smooth = (cfg.aimbot_smooth < 1.0f) ? 1.0f : cfg.aimbot_smooth;
                    float newPitch = curAim[0] + (bestPitch - curAim[0]) / smooth;
                    float newYaw   = curAim[1] + (bestYaw   - curAim[1]) / smooth;

                    float outAim[2] = { newPitch, newYaw };
                    WriteMemory(aimAddr, outAim, sizeof(outAim));
                }
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
}
