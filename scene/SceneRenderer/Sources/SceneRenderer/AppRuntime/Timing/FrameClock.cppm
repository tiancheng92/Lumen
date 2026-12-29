module;

export module sr.timer:frame_timer;
import sr.core;
import rstd.cppstd;

import :thread_timer;

export namespace sr
{

class FrameTimer : NoCopy, NoMove {
    constexpr static usize FRAMETIME_QUEUE_SIZE { 5 };

public:
    FrameTimer(std::function<void()> callback = {});
    ~FrameTimer();

    void SetCallback(const std::function<void()>&);

    void SetDisplayClock(std::function<void(u16)> clock) { m_display_clock = std::move(clock); }
    bool UsesDisplayClock() const { return bool(m_display_clock); }
    bool Tick(double step = 0);
    void Run();
    void Stop();

    u16    RequiredFps() const;
    bool   Running() const;
    double FrameTime() const;
    double IdeaTime() const;

    void SetRequiredFps(u16);

    void FrameBegin();
    void FrameEnd(bool scheduled);

private:
    void AddFrametime(std::chrono::microseconds);
    void UpdateFrametime();

    std::function<void()>                 m_callback;
    std::deque<std::chrono::microseconds> m_frametime_queue;

    u16                                    m_req_fps;
    std::atomic<std::chrono::microseconds> m_frametime;
    std::atomic<std::chrono::microseconds> m_ideatime;
    std::atomic<i32>                       m_frame_busy_count;

    std::function<void(u16)> m_display_clock;
    std::atomic<bool>        m_display_running { false };
    std::atomic<double>      m_display_step { 0 };
    ThreadTimer m_timer;

    std::chrono::time_point<std::chrono::steady_clock> m_clock;
};

} // namespace sr
