#include <cstdint>
#include <atomic>
#include <mutex>
#include <vector>
#include <string>

namespace oll {

struct FFEntity {
    uint64_t address;
    float screen_x, screen_y;
    float head_x, head_y;
    float distance;
    float health;
    int team;
    char name[24];
    bool visible;
};

struct FFConfig {
    bool aimbot = false;
    bool esp_box = false;
    bool esp_line = false;
    bool esp_health = false;
    bool esp_name = false;
    float aimbot_fov = 150.0f;
    float aimbot_smooth = 2.0f;
};

class GameReader {
public:
    static GameReader& Instance();

    void Start();
    void Stop();

    void SetConfig(const FFConfig& cfg);
    FFConfig GetConfig() const;

    std::vector<FFEntity> GetSnapshot() const;

    // diagnóstico
    uint64_t MatchGameAddr() const;
    int      PlayerCount() const;
    bool     HaveTaskPort() const;

private:
    GameReader() = default;
    ~GameReader() = default;

    void LoopThread();
    void AimbotThread();

    mutable std::mutex mu_;
    std::vector<FFEntity> entities_;
    FFConfig cfg_;
    std::atomic<bool> running_{false};
    std::atomic<uint64_t> mg_{0};
    std::atomic<uint64_t> gf_{0};
    std::atomic<uint64_t> local_{0};
    std::atomic<int> count_{0};
    std::atomic<bool> taskOk_{false};
};

} // namespace oll
