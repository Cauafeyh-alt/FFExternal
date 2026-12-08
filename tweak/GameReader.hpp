#ifndef GAMEREADER_HPP
#define GAMEREADER_HPP

#include <vector>
#include <mutex>
#include <atomic>
#include <thread>
#include <cstdint>

namespace oll {

struct FFConfig {
    bool aimbot = false;
    bool esp_box = false;
    bool esp_line = false;
    bool esp_health = false;
    bool esp_name = false;
    float aimbot_fov = 195.0f;    // cone do aimbot
    float aimbot_smooth = 2.0f;
    float fov = 60.0f;            // Goirola usou `GetConfig().fov` no W2S
};

struct FFEntity {
    uint64_t address = 0;
    float health = 0.0f;
    int team = 0;
    float screen_x = 0.0f, screen_y = 0.0f;
    float head_x = 0.0f, head_y = 0.0f;
    bool visible = false;
    float distance = 0.0f;
    char name[32] = {0};
};

class GameReader {
public:
    static GameReader& Instance();
    ~GameReader();

    void Start();
    void Stop();
    void SetConfig(const FFConfig& c);
    FFConfig GetConfig() const;
    std::vector<FFEntity> GetSnapshot() const;
    
    uint64_t MatchGameAddr() const;
    int PlayerCount() const;
    bool HaveTaskPort() const;

private:
    GameReader() = default;
    GameReader(const GameReader&) = delete;
    GameReader& operator=(const GameReader&) = delete;

    void LoopThread();
    void AimbotThread();

    mutable std::mutex mu_;
    FFConfig cfg_;
    std::vector<FFEntity> entities_;
    std::atomic<uint64_t> mg_{0};
    std::atomic<uint64_t> gf_{0};
    std::atomic<uint64_t> local_{0};
    std::atomic<int> count_{0};
    std::atomic<bool> taskOk_{false};
    std::atomic<bool> running_{false};

    std::thread loopThread_;
    std::thread aimbotThread_;
};

} // namespace oll

#endif