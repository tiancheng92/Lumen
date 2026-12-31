#include "../../Sources/SceneRenderer/Host/macOS/MacDesktopHost.h"
#include "ControlChannel.h"
#include "SceneSnapshot.h"

#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <execinfo.h>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <sys/event.h>
#include <sys/types.h>
#include <thread>
#include <unistd.h>
#include <vector>
#include <xlocale.h>

import sr.json;
import rstd.cppstd;
import rstd.log;
import sr.scene_wallpaper;
import sr.utils;

// Crash handler: print backtrace on fatal signals
namespace {
void CrashHandler(int sig) {
    const char* name = "UNKNOWN";
    switch (sig) {
    case SIGSEGV: name = "SIGSEGV"; break;
    case SIGABRT: name = "SIGABRT"; break;
    case SIGBUS:  name = "SIGBUS";  break;
    case SIGILL:  name = "SIGILL";  break;
    case SIGFPE:  name = "SIGFPE";  break;
    }
    std::cerr << "[SceneWallpaper] CRASH: signal " << sig << " (" << name << ")" << std::endl;
    void* callstack[64];
    int frames = backtrace(callstack, 64);
    char** symbols = backtrace_symbols(callstack, frames);
    std::cerr << "[SceneWallpaper] Backtrace (" << frames << " frames):" << std::endl;
    for (int i = 0; i < frames; ++i) {
        std::cerr << "  " << i << ": " << (symbols[i] ? symbols[i] : "???") << std::endl;
    }
    free(symbols);
    std::cerr << std::flush;
    std::_Exit(128 + sig);
}
void InstallCrashHandler() {
    signal(SIGSEGV, CrashHandler);
    signal(SIGABRT, CrashHandler);
    signal(SIGBUS,  CrashHandler);
    signal(SIGILL,  CrashHandler);
    signal(SIGFPE,  CrashHandler);
}

// Terminate when the parent dies.
//
// This renderer is spawned as a child of Mirage.app and driven over stdin. If
// the parent crashes or is force-quit, an orphaned renderer keeps drawing a
// fullscreen desktop-level window that the user has no way to close, so the
// child must not outlive the parent. Stdin EOF already covers a clean parent
// exit (see SceneControlReader), but the control channel is optional and is
// only started after Vulkan init + scene load, so it does not cover the
// startup window or a --control-stdin-less run.
//
// kqueue/EVFILT_PROC/NOTE_EXIT is the reliable macOS mechanism: it fires as
// soon as the watched pid exits, regardless of how it died. If registration
// fails (parent already gone, pid reused, kqueue unavailable) we fall back to
// polling getppid(), which becomes 1 once we are reparented to launchd.
void ParentDeathWatchdogLoop(pid_t parent) {
    const int kq = ::kqueue();
    if (kq >= 0) {
        struct kevent change {};
        EV_SET(&change, (uintptr_t)parent, EVFILT_PROC, EV_ADD | EV_ENABLE, NOTE_EXIT, 0, nullptr);
        if (::kevent(kq, &change, 1, nullptr, 0, nullptr) == 0) {
            for (;;) {
                struct kevent event {};
                const int     n = ::kevent(kq, nullptr, 0, &event, 1, nullptr);
                if (n < 0 && errno == EINTR) continue;
                break; // n > 0: NOTE_EXIT delivered. n < 0: the filter is gone.
            }
            ::close(kq);
            return;
        }
        ::close(kq);
    }
    while (::getppid() == parent) {
        std::this_thread::sleep_for(std::chrono::milliseconds(500));
    }
}

void StartParentDeathWatchdog() {
    const pid_t parent = ::getppid();
    // Already reparented to launchd (or launched directly by it): there is no
    // owning parent to follow, so watching would mean quitting immediately.
    if (parent <= 1) return;
    std::thread([parent]() {
        ParentDeathWatchdogLoop(parent);
        std::cerr << "[SceneWallpaper] parent process exited; shutting down" << std::endl;
        SceneRendererMacDesktopStop(nullptr);
        // The graceful path needs a running NSApp run loop, which may not have
        // started yet (the parent can die during Vulkan/scene init while the
        // main thread is still blocked). Give it a moment, then leave for real
        // rather than linger as an unclosable fullscreen window.
        std::this_thread::sleep_for(std::chrono::seconds(2));
        std::_Exit(0);
    }).detach();
}
} // namespace

namespace
{

struct Resolution {
    std::uint32_t width { 0 };
    std::uint32_t height { 0 };
};

struct Options {
    std::string               assets_dir;
    std::string               scene_pkg;
    std::string               cache_dir;
    std::string               user_properties;
    std::string               runtime_settings;
    std::optional<Resolution> resolution;
    std::optional<std::array<double, 2>> mouse_position;
    std::uint32_t             fps { 30 };
    std::uint32_t             input_hz { 60 };
    std::uint32_t             msaa { 1 };
    double                    render_scale { 1.0 };
    sr::WallpaperPosition     position;
    std::array<float, 3>       color_adjustment { 1.0f, 1.0f, 1.0f };
    sr::FillMode              fill_mode { sr::FillMode::ASPECTCROP };
    std::uint32_t             screen { 0 };
    std::uint32_t             display_id { 0 };
    int                       run_seconds { 0 };
    bool                      valid_layer { false };
    bool                      graphviz { false };
    bool                      muted { false };
    bool                      control_stdin { false };
    bool                      deferred_show { false };
    bool                      spectrum_enabled { true };
    bool                      external_spectrum { false };
    bool                      load_from_memory { false };
    bool                      metalfx { false };
};

struct MirrorMouseGroup {
    int inside_count { 0 };
};

struct AppState {
    std::uint32_t       display { 0 };
    sr::SceneWallpaper* wallpaper { nullptr };
    std::atomic<double> presentation_time { 0 };
    std::atomic<bool>   display_paused { false };
    void*               desktop { nullptr };
    bool                cursor_inside { false };
    std::shared_ptr<MirrorMouseGroup> mouse_group;
    std::chrono::steady_clock::time_point started_at { std::chrono::steady_clock::now() };
};

std::mutex& LifecycleOutputMutex() {
    static std::mutex mutex;
    return mutex;
}

void EmitLifecycleEvent(const AppState* state, std::string_view event, std::uint32_t window_id = 0,
                        bool mirrored = false) {
    const auto elapsed = state == nullptr
                             ? 0
                             : std::chrono::duration_cast<std::chrono::milliseconds>(
                                   std::chrono::steady_clock::now() - state->started_at)
                                   .count();
    std::lock_guard lock(LifecycleOutputMutex());
    std::cout << "{\"event\":\"" << event << "\",\"elapsed_ms\":" << elapsed;
    if (state) std::cout << ",\"display\":" << state->display;
    if (window_id != 0) std::cout << ",\"window_id\":" << window_id;
    if (mirrored) std::cout << ",\"mirrored\":true";
    std::cout << "}\n" << std::flush;
}

void EmitAudioDemand(std::uint32_t display, bool needed, bool timeline) {
    std::lock_guard lock(LifecycleOutputMutex());
    std::cout << "{\"display\":" << display << ",\"event\":\"audio-demand\",\"needed\":"
              << (needed ? "true" : "false") << ",\"timeline\":"
              << (timeline ? "true" : "false") << "}\n" << std::flush;
}

std::string JsonEscaped(std::string_view text) {
    static constexpr char kHex[] = "0123456789abcdef";
    std::string           out;
    out.reserve(text.size() + 8);
    for (const char c : text) {
        const auto byte = static_cast<unsigned char>(c);
        if (c == '"' || c == '\\') {
            out.push_back('\\');
            out.push_back(c);
        } else if (byte < 0x20) {
            out += "\\u00";
            out.push_back(kHex[(byte >> 4) & 0xF]);
            out.push_back(kHex[byte & 0xF]);
        } else {
            out.push_back(c);
        }
    }
    return out;
}

void EmitUserShortcut(std::uint32_t display, std::string_view name, std::string_view target) {
    if (target.empty()) return;
    std::lock_guard lock(LifecycleOutputMutex());
    std::cout << "{\"display\":" << display << ",\"event\":\"open-shortcut\",\"name\":\"" << JsonEscaped(name)
              << "\",\"value\":\"" << JsonEscaped(target) << "\"}\n" << std::flush;
}

/// Answers a {"cmd":"snapshot"} request. The token is echoed verbatim so the app
/// can match the reply; it is a UUID the app generated, but quote-escape it
/// anyway rather than trusting the shape of an inbound string.
void EmitSnapshotDone(std::uint32_t display, const std::string& token, bool ok) {
    std::string escaped;
    escaped.reserve(token.size());
    for (const char c : token) {
        if (c == '"' || c == '\\') escaped.push_back('\\');
        // Control characters would produce invalid JSON; a UUID has none.
        if (static_cast<unsigned char>(c) < 0x20) continue;
        escaped.push_back(c);
    }
    std::lock_guard lock(LifecycleOutputMutex());
    std::cout << "{\"display\":" << display << ",\"event\":\"snapshot-done\",\"token\":\"" << escaped
              << "\",\"ok\":" << (ok ? "true" : "false") << "}\n" << std::flush;
}

void PrintUsage(const char* argv0) {
    std::cerr
        << "Usage: " << (argv0 != nullptr ? argv0 : "SceneWallpaper")
        << " [options] <assets> <scene.pkg>\n\n"
        << "Options:\n"
        << "  -f, --fps N                 Render FPS (default 30)\n"
        << "  -R, --resolution WxH        Override render resolution\n"
        << "      --render-scale S        Render scale 0.25..1.0 (default 1.0)\n"
        << "      --fill MODE             cover, contain or stretch\n"
        << "      --position-x N          Horizontal crop position 0..1 (default 0.5)\n"
        << "      --position-y N          Vertical crop position 0..1 (default 0.5)\n"
        << "      --metalfx               Enable MetalFX Spatial scaling\n"
        << "  -C, --cache-path DIR        Cache directory\n"
        << "  -M, --msaa N                MSAA samples for screen RT\n"
        << "  -P, --user-properties FILE  JSON object of WE user properties\n"
        << "  -V, --valid-layer           Enable Vulkan validation layer\n"
        << "  -G, --graphviz              Emit graph.dot for the render graph\n"
        << "      --mouse-position X,Y    Initial normalized mouse position\n"
        << "      --input-hz N            Desktop mouse polling rate (default 60)\n"
        << "      --screen N              Screen index to cover (default 0 = main)\n"
        << "      --display-id N          Core Graphics display ID to cover\n"
        << "      --muted                 Start with audio muted\n"
        << "      --control-stdin         Accept live JSON control commands on stdin\n"
        << "      --deferred-show         Keep the window transparent until activated\n"
        << "      --no-spectrum           Disable audio response\n"
        << "      --external-spectrum     Receive spectrum from stdin\n"
        << "      --load-from-memory      Keep the wallpaper package in memory\n"
        << "      --run-seconds N         Exit after N seconds (test helper)\n";
}

bool ParseUInt(std::string_view text, std::uint32_t& out) {
    if (text.empty()) return false;
    std::uint32_t value = 0;
    auto          r     = std::from_chars(text.data(), text.data() + text.size(), value);
    if (r.ec != std::errc {} || r.ptr != text.data() + text.size()) return false;
    out = value;
    return true;
}

bool ParseInt(std::string_view text, int& out) {
    if (text.empty()) return false;
    int  value = 0;
    auto r     = std::from_chars(text.data(), text.data() + text.size(), value);
    if (r.ec != std::errc {} || r.ptr != text.data() + text.size()) return false;
    out = value;
    return true;
}

bool ParseDouble(std::string_view text, double& out) {
    if (text.empty()) return false;
    std::string value_text(text);
    char*       parsed_end = nullptr;
    static locale_t c_locale = newlocale(LC_NUMERIC_MASK, "C", nullptr);
    errno = 0;
    const double value = c_locale != nullptr
                             ? strtod_l(value_text.c_str(), &parsed_end, c_locale)
                             : std::strtod(value_text.c_str(), &parsed_end);
    if (errno == ERANGE || parsed_end != value_text.data() + value_text.size() ||
        ! std::isfinite(value)) {
        return false;
    }
    out = value;
    return true;
}

std::optional<Resolution> ParseResolution(std::string_view text) {
    const auto x = text.find('x');
    if (x == std::string_view::npos) return std::nullopt;
    std::uint32_t w = 0;
    std::uint32_t h = 0;
    if (! ParseUInt(text.substr(0, x), w)) return std::nullopt;
    if (! ParseUInt(text.substr(x + 1), h)) return std::nullopt;
    if (w == 0 || h == 0) return std::nullopt;
    return Resolution { w, h };
}

std::optional<std::array<double, 2>> ParseMousePosition(std::string_view text) {
    const auto comma = text.find(',');
    if (comma == std::string_view::npos) return std::nullopt;
    double x = 0.0;
    double y = 0.0;
    auto   xs = text.substr(0, comma);
    auto   ys = text.substr(comma + 1);
    if (! ParseDouble(xs, x) || ! ParseDouble(ys, y)) return std::nullopt;
    return std::array { std::clamp(x, 0.0, 1.0), std::clamp(y, 0.0, 1.0) };
}

bool ParseArgs(int argc, char** argv, Options& out) {
    std::vector<std::string> positional;
    auto require_value = [&](int& i, std::string_view opt) -> const char* {
        if (i + 1 >= argc) {
            std::cerr << opt << " requires a value\n";
            return nullptr;
        }
        return argv[++i];
    };

    for (int i = 1; i < argc; ++i) {
        std::string_view arg { argv[i] };
        if (arg == "-h" || arg == "--help") {
            PrintUsage(argv[0]);
            std::exit(0);
        } else if (arg == "-V" || arg == "--valid-layer") {
            out.valid_layer = true;
        } else if (arg == "-G" || arg == "--graphviz") {
            out.graphviz = true;
        } else if (arg == "--muted") {
            out.muted = true;
        } else if (arg == "--control-stdin") {
            out.control_stdin = true;
        } else if (arg == "--deferred-show") {
            out.deferred_show = true;
        } else if (arg == "--no-spectrum") {
            out.spectrum_enabled = false;
        } else if (arg == "--external-spectrum") {
            out.external_spectrum = true;
        } else if (arg == "--load-from-memory") {
            out.load_from_memory = true;
        } else if (arg == "--metalfx") {
            out.metalfx = true;
        } else if (arg == "--screen") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseUInt(value, out.screen)) return false;
        } else if (arg == "--display-id") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseUInt(value, out.display_id) || out.display_id == 0) return false;
        } else if (arg == "-f" || arg == "--fps") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseUInt(value, out.fps)) return false;
        } else if (arg == "-R" || arg == "--resolution") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            out.resolution = ParseResolution(value);
            if (! out.resolution) return false;
        } else if (arg == "--render-scale") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseDouble(value, out.render_scale)) return false;
            out.render_scale = std::clamp(out.render_scale, 0.25, 1.0);
        } else if (arg == "--position-x" || arg == "--position-y") {
            const char* value = require_value(i, arg);
            double coordinate = 0.5;
            if (value == nullptr || !ParseDouble(value, coordinate)) return false;
            (arg == "--position-x" ? out.position.x : out.position.y) = std::clamp(coordinate, 0.0, 1.0);
        } else if (arg == "--brightness" || arg == "--contrast" || arg == "--saturation") {
            const char* value = require_value(i, arg);
            double number = 1.0;
            if (value == nullptr || !ParseDouble(value, number)) return false;
            const std::size_t index = arg == "--brightness" ? 0 : (arg == "--contrast" ? 1 : 2);
            out.color_adjustment[index] = static_cast<float>(std::clamp(number, 0.0, 2.0));
        } else if (arg == "--fill") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            const std::string_view mode(value);
            if (mode == "cover") out.fill_mode = sr::FillMode::ASPECTCROP;
            else if (mode == "contain") out.fill_mode = sr::FillMode::ASPECTFIT;
            else if (mode == "stretch") out.fill_mode = sr::FillMode::STRETCH;
            else return false;
        } else if (arg == "-C" || arg == "--cache-path") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            out.cache_dir = value;
        } else if (arg == "-M" || arg == "--msaa") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseUInt(value, out.msaa)) return false;
        } else if (arg == "-P" || arg == "--user-properties") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            out.user_properties = value;
        } else if (arg == "--runtime") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            out.runtime_settings = value;
        } else if (arg == "--mouse-position") {
            const char* value = require_value(i, arg);
            if (value == nullptr) return false;
            out.mouse_position = ParseMousePosition(value);
            if (! out.mouse_position) return false;
        } else if (arg == "--input-hz") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseUInt(value, out.input_hz)) return false;
        } else if (arg == "--run-seconds") {
            const char* value = require_value(i, arg);
            if (value == nullptr || ! ParseInt(value, out.run_seconds)) return false;
        } else if (! arg.empty() && arg.front() == '-') {
            std::cerr << "Unknown option: " << arg << "\n";
            return false;
        } else {
            positional.emplace_back(arg);
        }
    }

    if (positional.size() != 2) {
        PrintUsage(argv[0]);
        return false;
    }
    out.assets_dir = positional[0];
    out.scene_pkg  = positional[1];
    if (out.fps < 5) out.fps = 5;
    if (out.input_hz == 0) out.input_hz = 60;
    return true;
}

bool LoadUserProperties(const std::string& path, sr::SceneWallpaperConfig& config) {
    if (path.empty()) return true;
    std::ifstream is(path);
    if (! is) {
        std::cerr << "--user-properties: cannot open '" << path << "'\n";
        return false;
    }
    std::stringstream ss;
    ss << is.rdbuf();
    auto parsed = sr::ParseJson(ss.str(), { .allow_comments = true });
    if (parsed.is_err()) {
        std::cerr << "--user-properties: '" << path << "' is not a JSON object\n";
        return false;
    }
    auto value = parsed.unwrap();
    if (! value.is_object()) {
        std::cerr << "--user-properties: '" << path << "' is not a JSON object\n";
        return false;
    }
    auto object = value.as_object();
    (*object)->iter().for_each([&](auto entry) {
        auto [key, value] = entry;
        config.user_properties.insert(
            ::alloc::string::String::make(key->as_str()), value->clone());
    });
    return true;
}

void MouseMoveCallback(double x, double y, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    if (state == nullptr || state->wallpaper == nullptr) return;
    state->wallpaper->mouseInput(x, y);
}

void MouseButtonCallback(int button, int down, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    if (state == nullptr || state->wallpaper == nullptr) return;
    state->wallpaper->mouseButton(button, down != 0);
}

void MouseEnterCallback(int entered, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    if (state == nullptr || state->wallpaper == nullptr) return;
    const bool inside = entered != 0;
    if (state->mouse_group) {
        if (inside && ! state->cursor_inside) {
            state->cursor_inside = true;
            if (++state->mouse_group->inside_count == 1) state->wallpaper->mouseEnter(true);
        } else if (! inside && state->cursor_inside) {
            state->cursor_inside = false;
            if (--state->mouse_group->inside_count == 0) state->wallpaper->mouseEnter(false);
        } else if (! inside && state->mouse_group->inside_count == 0) {
            state->wallpaper->mouseEnter(false);
        }
        return;
    }
    state->cursor_inside = inside;
    state->wallpaper->mouseEnter(inside);
}

void MirrorWakeCallback(void* userdata) {
    SceneRendererMacDesktopWake(userdata);
}

void FirstFramePresentedCallback(std::uint32_t window_id, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    EmitLifecycleEvent(state, "first-frame-presented", window_id);
}

void PresentedCallback(std::uint32_t window_id, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    EmitLifecycleEvent(state, "presented", window_id);
}

void ActivatedCallback(std::uint32_t window_id, void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    EmitLifecycleEvent(state, "activated", window_id);
}

void ActivationFailedCallback(void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    EmitLifecycleEvent(state, "activation-failed");
}

void DeactivatedCallback(void* userdata) {
    auto* state = static_cast<AppState*>(userdata);
    EmitLifecycleEvent(state, "deactivated");
}

std::uint32_t ClampRenderExtent(std::uint32_t value, std::uint32_t fallback) {
    if (value == 0) value = fallback;
    return std::clamp<std::uint32_t>(value, 500u, 65535u);
}

} // namespace

struct DesktopSession {
    AppState state;
    std::unique_ptr<sr::SceneWallpaper> wallpaper;
    std::optional<mirage::SceneControlChannel> control;
    std::optional<std::uint32_t> mirror_of;
    std::vector<std::uint32_t> mirrors;
    Options launch_options;
    std::uint32_t render_width { 0 };
    std::uint32_t render_height { 0 };
    std::uint32_t max_fps { 60 };
    std::uint32_t requested_fps { 30 };
    std::uint32_t effective_fps { 30 };
    bool display_paused { false };
    bool effective_paused { false };
    bool display_muted { true };
    bool effective_muted { true };
    bool playback_deferred { false };
    bool deactivated { false };
    std::atomic<bool> audio_needed { false };
    std::atomic<bool> audio_timeline { false };

    ~DesktopSession() {
        if (state.cursor_inside && state.mouse_group) {
            state.cursor_inside = false;
            if (--state.mouse_group->inside_count == 0 && state.wallpaper)
                state.wallpaper->mouseEnter(false);
        }
        state.wallpaper = nullptr;
        control.reset();
        wallpaper.reset();
        if (state.desktop) SceneRendererMacDesktopDestroy(state.desktop);
    }
};

static bool PrepareDesktop(DesktopSession& session, const Options& options, bool attached) {
    auto& state = session.state;
    if (!attached) state.display = options.display_id;
    const auto display = state.display;
    session.launch_options = options;
    session.requested_fps = options.fps;
    session.effective_fps = options.fps;
    session.display_muted = options.muted;
    session.effective_muted = options.muted;
    state.mouse_group = std::make_shared<MirrorMouseGroup>();
    auto& wallpaper = session.wallpaper;
    wallpaper = std::make_unique<sr::SceneWallpaper>();
    state.wallpaper = wallpaper.get();

    SceneRendererMacDesktopConfig desktop_config {
        .title        = "SceneRenderer Wallpaper",
        .input_hz     = options.input_hz,
        .screen_index = options.screen,
        .display_id   = options.display_id,
        .deferred_show = options.deferred_show,
    };
    SceneRendererMacDesktopCallbacks callbacks {
        .mouse_move   = MouseMoveCallback,
        .mouse_button = MouseButtonCallback,
        .mouse_enter  = MouseEnterCallback,
        .display_tick = [](double step, double target, void* data) {
            auto* state = static_cast<AppState*>(data);
            state->presentation_time.store(target, std::memory_order_relaxed);
            return state->wallpaper && state->wallpaper->displayTick(step);
        },
        .closed       = [](void* data) {
            EmitLifecycleEvent(static_cast<AppState*>(data), "renderer-error");
        },
        .redraw_requested =
            [](void* userdata) {
                auto* state = static_cast<AppState*>(userdata);
                if (state->wallpaper) state->wallpaper->requestFrame();
            },
        .first_frame_presented = FirstFramePresentedCallback,
        .presented             = PresentedCallback,
        .activated             = ActivatedCallback,
        .activation_failed     = ActivationFailedCallback,
        .deactivated           = DeactivatedCallback,
        .userdata              = &state,
    };
    state.desktop = SceneRendererMacDesktopCreate(&desktop_config, callbacks);
    if (state.desktop == nullptr) {
        std::cerr << "Failed to create macOS desktop wallpaper host\n";
        return false;
    }

    if (!attached) StartParentDeathWatchdog();

    std::uint32_t render_width  = SceneRendererMacDesktopPixelWidth(state.desktop);
    std::uint32_t render_height = SceneRendererMacDesktopPixelHeight(state.desktop);
    session.max_fps = SceneRendererMacDesktopMaxFPS(state.desktop);
    if (options.resolution) {
        render_width  = options.resolution->width;
        render_height = options.resolution->height;
    } else {
        render_width = static_cast<std::uint32_t>(
            std::lround(static_cast<double>(render_width) * options.render_scale));
        render_height = static_cast<std::uint32_t>(
            std::lround(static_cast<double>(render_height) * options.render_scale));
    }
    session.render_width  = ClampRenderExtent(render_width, 1920);
    session.render_height = ClampRenderExtent(render_height, 1080);

    std::function<void(uint16_t)> display_clock;
    if (SceneRendererMacDesktopHasDisplayClock(state.desktop))
        display_clock = [desktop = state.desktop](uint16_t fps) {
            SceneRendererMacDesktopSetDisplayRate(desktop, fps);
        };
    if (! wallpaper->init(std::move(display_clock))) {
        std::cerr << "Failed to initialize SceneWallpaper runtime\n";
        return false;
    }

    sr::SceneWallpaperConfig config;
    config.assets_dir      = options.assets_dir;
    config.source_pkg_path = options.scene_pkg;
    config.graphviz        = options.graphviz;
    config.fps             = options.fps;
    config.position        = options.position;
    config.color_adjustment = options.color_adjustment;
    config.fill_mode       = options.fill_mode;
    config.muted           = options.muted;
    config.spectrum_enabled = options.spectrum_enabled;
    config.external_spectrum = options.external_spectrum;
    config.load_from_memory = options.load_from_memory;
    if (attached) {
        const auto* home = std::getenv("HOME");
        if (!home || !*home) return false;
        config.script_storage_dir = (std::filesystem::path(home).parent_path() /
            std::to_string(options.display_id) / "Library/Application Support/Mirage/SceneStorage").string();
    }
    config.script_storage_callback = [display](std::string snapshot) {
        std::lock_guard lock(LifecycleOutputMutex());
        std::cout << "{\"display\":" << display << ",\"event\":\"script-storage\",\"values\":" << snapshot << "}\n" << std::flush;
    };
    if (options.cache_dir.empty())
        config.cache_dir = sr::platform::GetCachePath("SceneRenderer");
    else
        config.cache_dir = options.cache_dir;
    // Migration must look in the physical display's old cache, even on an attached channel.
    if (const char* root = std::getenv("LUMEN_SCENE_LEGACY_CACHE"); root && *root) {
        const auto legacy = std::filesystem::path(root) / std::to_string(options.display_id);
        std::error_code ec;
        if (std::filesystem::is_directory(legacy / "script_localstorage", ec))
            config.cache_dir = legacy.string();
    }

    if (!options.runtime_settings.empty()) {
        std::ifstream file(options.runtime_settings);
        std::string source(std::istreambuf_iterator<char>(file), {});
        auto parsed = sr::ParseJson(source, { .allow_comments = false });
        if (!file || parsed.is_err()) {
            return false;
        }
        auto runtime = parsed.unwrap();
        if (!runtime.is_object()) {
            return false;
        }
        if (auto speed = runtime.get("speed"); speed.is_some())
            config.speed = static_cast<float>((*speed)->as_f64().unwrap_or(1.0));
        config.script_storage_snapshot = "{}";
        config.script_storage_callback = {};
        if (auto colors = runtime.get("colorAdjustment"); colors.is_some() && (*colors)->is_object()) {
            constexpr std::array<const char*, 3> keys { "brightness", "contrast", "saturation" };
            for (std::size_t i = 0; i < keys.size(); ++i) {
                if (auto number = (*colors)->get(keys[i]); number.is_some())
                    config.color_adjustment[i] = static_cast<float>((*number)->as_f64().unwrap_or(1.0));
            }
        }
        if (auto storage = runtime.get("scriptStorage"); storage.is_some() && (*storage)->is_object())
            config.script_storage_snapshot = sr::Dump(**storage);
    }

    if (! LoadUserProperties(options.user_properties, config)) {
        return false;
    }

    sr::RenderInitInfo info;
    info.live_frame_owner = wallpaper.get();
    info.enable_valid_layer = options.valid_layer;
    const bool use_metalfx = options.metalfx &&
                             SceneRendererMacDesktopPrepareMetalFX(state.desktop);
    info.offscreen          = use_metalfx;
    if (const char* directory = std::getenv("SCENERENDERER_DIAGNOSTICS_DIR")) {
        std::ofstream mode(std::string(directory) + "/presentation.json");
        mode << "{\"metalfx_requested\":" << (options.metalfx ? "true" : "false")
             << ",\"metalfx_presenter\":" << (use_metalfx ? "true" : "false") << "}\n";
    }
    info.width              = ClampRenderExtent(render_width, 1920);
    info.height             = ClampRenderExtent(render_height, 1080);
    info.msaa_samples       = options.msaa;
    info.allow_on_demand         = true;
    info.frame_activity_callback = [&state](bool running) {
        const bool paused = ! running || state.display_paused.load(std::memory_order_relaxed);
        SceneRendererMacDesktopSetPaused(state.desktop, paused);
    };
    info.redraw_callback    = [&state]() {
        SceneRendererMacDesktopWake(state.desktop);
    };
    info.failure_callback = [&state, controlled = options.control_stdin](VkResult) {
        EmitLifecycleEvent(&state, "renderer-error");
        if (!controlled) SceneRendererMacDesktopStop(state.desktop);
    };
    if (use_metalfx) {
        info.metal_frame_callback = [&state](void* texture, void* command_queue,
                                             std::uint32_t width,
                                             std::uint32_t height) {
            SceneRendererMacDesktopPresentMetalFrame(state.desktop, texture, command_queue,
                                                      width, height);
        };
    } else {
        void* metal_layer = SceneRendererMacDesktopMetalLayer(state.desktop);
        if (metal_layer == nullptr) {
            std::cerr << "Failed to obtain CAMetalLayer for Vulkan surface\n";
            return false;
        }
        info.metal_layer = metal_layer;
        info.metal_presentation_time = [&state] {
            return state.presentation_time.exchange(0.0, std::memory_order_relaxed);
        };
        info.surface_info.instanceExts.emplace_back(VK_KHR_SURFACE_EXTENSION_NAME);
        info.surface_info.instanceExts.emplace_back(VK_EXT_METAL_SURFACE_EXTENSION_NAME);
        info.surface_info.createSurfaceOp =
            [metal_layer](VkInstance instance, VkSurfaceKHR* surface) {
                auto create_surface = reinterpret_cast<PFN_vkCreateMetalSurfaceEXT>(
                    vkGetInstanceProcAddr(instance, "vkCreateMetalSurfaceEXT"));
                if (create_surface == nullptr) return VK_ERROR_EXTENSION_NOT_PRESENT;
                VkMetalSurfaceCreateInfoEXT create_info {
                    .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
                    .pNext = nullptr,
                    .flags = 0,
                    .pLayer = metal_layer,
                };
                return create_surface(instance, &create_info, nullptr, surface);
            };
    }

    wallpaper->setOnAudioDemand([&session, display, desktop = state.desktop](bool needed, bool timeline, bool scripted) {
        session.audio_needed.store(needed, std::memory_order_relaxed);
        session.audio_timeline.store(timeline, std::memory_order_relaxed);
        SceneRendererMacDesktopSetScripted(desktop, scripted);
        EmitAudioDemand(display, needed, timeline);
    });
    wallpaper->setOnPositionAvailability([display](bool x, bool y) {
        std::lock_guard lock(LifecycleOutputMutex());
        std::cout << "{\"display\":" << display << ",\"event\":\"position-availability\",\"x\":" << (x ? "true" : "false")
                  << ",\"y\":" << (y ? "true" : "false") << "}\n" << std::flush;
    });
    wallpaper->setOnUserShortcut([display](std::string_view name, std::string_view target) {
        EmitUserShortcut(display, name, target);
    });
    wallpaper->configure(std::move(config));
    wallpaper->initVulkan(std::move(info));

    if (options.mouse_position) {
        wallpaper->mouseEnter(true);
        wallpaper->mouseInput((*options.mouse_position)[0], (*options.mouse_position)[1]);
    }

    if (options.run_seconds > 0) {
        void* desktop = state.desktop;
        std::thread([desktop, seconds = options.run_seconds]() {
            std::this_thread::sleep_for(std::chrono::seconds(seconds));
            SceneRendererMacDesktopStop(desktop);
        }).detach();
    }

    auto& control = session.control;
    if (options.control_stdin) {
        void* desktop = state.desktop;
        control.emplace(
            *wallpaper,
            [desktop](bool defer_playback) {
                SceneRendererMacDesktopActivate(desktop, defer_playback);
            },
            [desktop](bool keep_visible) {
                SceneRendererMacDesktopDeactivate(desktop, keep_visible);
            },
            [display, renderer = wallpaper.get()](const std::string& path, const std::string& token) {
                const bool ok = ! path.empty() && mirage::WriteSceneSnapshot(path, renderer, 4.0, [renderer] {
                    renderer->requestFrame();
                });
                EmitSnapshotDone(display, token, ok);
            },
            [display, renderer = wallpaper.get()](const std::string& token) {
                renderer->exportScriptStorage([display, token](std::string snapshot) {
                    std::lock_guard lock(LifecycleOutputMutex());
                    std::cout << "{\"display\":" << display << ",\"event\":\"script-storage\",\"token\":\"" << JsonEscaped(token)
                              << "\",\"values\":" << snapshot << "}\n" << std::flush;
                });
            },
            [desktop]() {
                SceneRendererMacDesktopCommitActivation(desktop);
            },
            [&state]() {
                EmitLifecycleEvent(&state, "quiesced");
            });
    }
    return true;
}

static bool WaitForScene(DesktopSession& session) {
    auto& state = session.state;
    auto& wallpaper = session.wallpaper;
    // Live control channel: Mirage.app pipes JSON commands on stdin to drive
    // property edits / pause / volume without restarting. EOF (parent died)
    // stops the run loop so the wallpaper never outlives its owner.
    //
    // Wait for Vulkan init AND scene load to finish before starting the stdin
    // control thread — otherwise a race between RenderInit/LoadScene message
    // dispatch and a premature stdin EOF (triggering NSApp stop / cleanup) can
    // cause "Sender::acquire on null" panics in the mpsc channel layer.
    if (! wallpaper->waitVulkanInited(30000)) {
        std::cerr << "Vulkan initialization timed out\n";
        return false;
    }
    EmitLifecycleEvent(&state, "vulkan-ready");
    {
        using clock   = std::chrono::steady_clock;
        auto deadline = clock::now() + std::chrono::seconds(30);
        while (clock::now() < deadline) {
            if (wallpaper->sceneReady()) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        if (! wallpaper->sceneReady()) {
            std::cerr << "Scene load timed out\n";
            return false;
        }
    }
    EmitLifecycleEvent(&state, "scene-ready");
    return true;
}

static bool MirrorResolutionEligible(const DesktopSession& leader, std::uint32_t mirror_width,
                                     std::uint32_t mirror_height, std::uint32_t mirror_max_fps) {
    if (leader.render_width == 0 || leader.render_height == 0 ||
        mirror_width == 0 || mirror_height == 0) return false;
    // Never upscale onto a higher-resolution display or cap a higher-refresh display.
    if (mirror_width > leader.render_width || mirror_height > leader.render_height) return false;
    if (mirror_max_fps > leader.max_fps) return false;
    const double leader_aspect = static_cast<double>(leader.render_width) / leader.render_height;
    const double mirror_aspect = static_cast<double>(mirror_width) / mirror_height;
    return std::abs(leader_aspect - mirror_aspect) <= 0.002 * std::max(leader_aspect, mirror_aspect);
}

static bool PrepareMirror(DesktopSession& session, DesktopSession& leader,
                          std::uint32_t leader_id, const Options& options) {
    if (leader.mirror_of.has_value() || leader.deactivated || ! leader.wallpaper ||
        ! leader.wallpaper->supportsMirrorOutput()) return false;
    if (leader.launch_options.metalfx || options.metalfx) return false;
    if (std::abs(options.render_scale - leader.launch_options.render_scale) > 1e-6 ||
        options.msaa != leader.launch_options.msaa) return false;

    auto& state = session.state;
    state.wallpaper = leader.wallpaper.get();
    state.mouse_group = leader.state.mouse_group;

    SceneRendererMacDesktopConfig desktop_config {
        .title         = "SceneRenderer Wallpaper",
        .input_hz      = options.input_hz,
        .screen_index  = options.screen,
        .display_id    = options.display_id,
        .deferred_show = options.deferred_show,
    };
    SceneRendererMacDesktopCallbacks callbacks {
        .mouse_move   = MouseMoveCallback,
        .mouse_button = MouseButtonCallback,
        .mouse_enter  = MouseEnterCallback,
        .display_tick = nullptr,
        .closed       = [](void* data) {
            EmitLifecycleEvent(static_cast<AppState*>(data), "renderer-error");
        },
        .redraw_requested =
            [](void* userdata) {
                auto* s = static_cast<AppState*>(userdata);
                if (s->wallpaper) s->wallpaper->requestFrame();
            },
        .first_frame_presented = FirstFramePresentedCallback,
        .presented             = PresentedCallback,
        .activated             = ActivatedCallback,
        .activation_failed     = ActivationFailedCallback,
        .deactivated           = DeactivatedCallback,
        .userdata              = &state,
    };

    void* desktop = SceneRendererMacDesktopCreate(&desktop_config, callbacks);
    if (desktop == nullptr) {
        state.wallpaper = nullptr;
        state.mouse_group.reset();
        return false;
    }

    std::uint32_t mirror_width = SceneRendererMacDesktopPixelWidth(desktop);
    std::uint32_t mirror_height = SceneRendererMacDesktopPixelHeight(desktop);
    const std::uint32_t mirror_max_fps = SceneRendererMacDesktopMaxFPS(desktop);
    if (options.resolution) {
        mirror_width = options.resolution->width;
        mirror_height = options.resolution->height;
    } else {
        mirror_width = static_cast<std::uint32_t>(
            std::lround(static_cast<double>(mirror_width) * options.render_scale));
        mirror_height = static_cast<std::uint32_t>(
            std::lround(static_cast<double>(mirror_height) * options.render_scale));
    }
    mirror_width = ClampRenderExtent(mirror_width, 1920);
    mirror_height = ClampRenderExtent(mirror_height, 1080);

    void* metal_layer = SceneRendererMacDesktopMetalLayer(desktop);
    if (metal_layer == nullptr ||
        ! MirrorResolutionEligible(leader, mirror_width, mirror_height, mirror_max_fps)) {
        SceneRendererMacDesktopDestroy(desktop);
        state.wallpaper = nullptr;
        state.mouse_group.reset();
        return false;
    }

    state.desktop = desktop;
    session.mirror_of = leader_id;
    session.launch_options = options;
    session.render_width = mirror_width;
    session.render_height = mirror_height;
    session.max_fps = mirror_max_fps;
    session.requested_fps = options.fps;
    session.effective_fps = options.fps;

    EmitLifecycleEvent(&state, "vulkan-ready");
    EmitLifecycleEvent(&state, "scene-ready", 0, /*mirrored=*/true);
    EmitAudioDemand(state.display,
                    leader.audio_needed.load(std::memory_order_relaxed),
                    leader.audio_timeline.load(std::memory_order_relaxed));

    if (! leader.wallpaper->addMirrorOutput(
            state.display, metal_layer, /*paused=*/false, MirrorWakeCallback, desktop)) {
        SceneRendererMacDesktopDestroy(desktop);
        state.desktop = nullptr;
        state.wallpaper = nullptr;
        state.mouse_group.reset();
        session.mirror_of.reset();
        return false;
    }
    leader.mirrors.push_back(state.display);
    return true;
}

extern "C" __attribute__((visibility("default"))) int MirageSceneWallpaperMain(int argc, char** argv) {
    static rstd::log::EnvLogger logger;
    rstd::log::set_logger(logger);
    rstd::log::set_max_level(logger.filter());

    InstallCrashHandler();

    Options options;
    if (! ParseArgs(argc, argv, options)) return 1;

    setenv("MVK_CONFIG_PRESENT_WITH_COMMAND_BUFFER", "1", /*overwrite=*/0);
    // Keep MoltenVK's submission-thread policy at the driver default. In 1.4.2,
    // SYNCHRONOUS_QUEUE_SUBMITS defaults to 1 and encodes on the caller thread;
    // it does not wait for GPU completion. Fences govern resource reuse below.

    std::map<std::uint32_t, DesktopSession> sessions;
    auto& primary = sessions[options.display_id];
    if (!PrepareDesktop(primary, options, false) || !WaitForScene(primary)) return 1;

    auto SyncLeaderPlayback = [&](std::uint32_t leader_id) {
        auto lit = sessions.find(leader_id);
        if (lit == sessions.end() || ! lit->second.wallpaper) return;
        auto& leader = lit->second;
        const bool leader_active = ! leader.display_paused && ! leader.deactivated;
        bool any_active = leader_active;
        bool any_unmuted = ! leader.display_muted && ! leader.deactivated;
        std::uint32_t max_fps = leader_active ? leader.requested_fps : 0u;

        for (std::uint32_t mid : leader.mirrors) {
            auto mit = sessions.find(mid);
            if (mit == sessions.end()) continue;
            auto& mirror = mit->second;
            const bool mirror_active = ! mirror.display_paused && ! mirror.deactivated;
            leader.wallpaper->setMirrorOutputPaused(mid, ! mirror_active);
            mirror.state.display_paused.store(! mirror_active, std::memory_order_relaxed);
            if (mirror.state.desktop) {
                SceneRendererMacDesktopSetPaused(mirror.state.desktop, ! mirror_active);
            }
            if (mirror_active) {
                any_active = true;
                max_fps = std::max(max_fps, mirror.requested_fps);
            }
            if (! mirror.display_muted && ! mirror.deactivated) any_unmuted = true;
        }

        const bool target_muted = ! any_unmuted;
        if (leader.effective_muted != target_muted) {
            leader.effective_muted = target_muted;
            leader.wallpaper->setMuted(target_muted);
        }

        leader.wallpaper->setLeaderPresentationPaused(! leader_active);
        leader.state.display_paused.store(! leader_active, std::memory_order_relaxed);
        if (leader.state.desktop) {
            SceneRendererMacDesktopSetPaused(leader.state.desktop, ! leader_active);
        }

        if (any_active) {
            const std::uint32_t target_fps = std::clamp<std::uint32_t>(max_fps, 5u, 240u);
            if (leader.effective_fps != target_fps) {
                leader.effective_fps = target_fps;
                leader.wallpaper->setFps(target_fps);
            }
            if (leader.effective_paused) {
                leader.effective_paused = false;
                leader.wallpaper->play();
            }
        } else if (! leader.effective_paused) {
            leader.effective_paused = true;
            leader.wallpaper->pause();
        }
    };

    auto HandleDisplayControl = [&](DesktopSession& session, std::uint32_t leader_id,
                                    bool is_mirror, std::string_view cmd, const char* line) {
        auto lit = sessions.find(leader_id);
        sr::SceneWallpaper* leader_wp =
            (lit != sessions.end() && lit->second.wallpaper) ? lit->second.wallpaper.get() : nullptr;

        if (session.playback_deferred &&
            (cmd == "pause" || cmd == "resume" || cmd == "play" || cmd == "power" ||
             cmd == "volume" || cmd == "muted")) {
            return;
        }

        if (cmd == "pause") {
            session.display_paused = true;
            SyncLeaderPlayback(leader_id);
        } else if (cmd == "muted") {
            auto parsed = sr::ParseJson(line, { .allow_comments = true });
            if (parsed.is_err()) return;
            auto msg = parsed.unwrap();
            auto value = msg.get("value");
            if (value.is_some() && (*value)->is_boolean()) {
                session.display_muted = *(*value)->as_bool();
                SyncLeaderPlayback(leader_id);
            }
        } else if (cmd == "resume" || cmd == "play") {
            const bool was_paused = session.display_paused;
            session.display_paused = false;
            SyncLeaderPlayback(leader_id);
            if (was_paused && leader_wp) leader_wp->requestFrame();
        } else if (cmd == "fps") {
            auto parsed = sr::ParseJson(line, { .allow_comments = true });
            if (parsed.is_err()) return;
            auto msg = parsed.unwrap();
            auto value = msg.get("value");
            if (value.is_some() && (*value)->is_number()) {
                if (auto number = (*value)->as_u64(); number.is_some()) {
                    session.requested_fps = std::clamp<std::uint32_t>(
                        static_cast<std::uint32_t>(*number), 5u, 240u);
                    SyncLeaderPlayback(leader_id);
                }
            }
        } else if (cmd == "power") {
            auto parsed = sr::ParseJson(line, { .allow_comments = true });
            if (parsed.is_err()) return;
            auto msg = parsed.unwrap();
            auto state_val = msg.get("state");
            if (state_val.is_none() || ! (*state_val)->is_string()) return;
            const std::string power = rstd::cppstd::to_string(*(*state_val)->as_str());
            if (power == "pause") {
                session.display_paused = true;
                SyncLeaderPlayback(leader_id);
                return;
            }
            if (power != "run" && power != "throttle") return;
            auto fps_val = msg.get("fps");
            if (fps_val.is_some() && (*fps_val)->is_number()) {
                if (auto number = (*fps_val)->as_u64(); number.is_some()) {
                    session.requested_fps = std::clamp<std::uint32_t>(
                        static_cast<std::uint32_t>(*number), 5u, 240u);
                }
            }
            const bool was_paused = session.display_paused;
            session.display_paused = false;
            SyncLeaderPlayback(leader_id);
            if (was_paused && leader_wp) leader_wp->requestFrame();
        } else if (cmd == "activate") {
            bool defer = false;
            if (auto parsed = sr::ParseJson(line, { .allow_comments = true }); parsed.is_ok()) {
                auto msg = parsed.unwrap();
                auto val = msg.get("deferPlayback");
                defer = val.is_some() && (*val)->as_bool().unwrap_or(false);
            }
            session.playback_deferred = defer;
            session.deactivated = false;
            if (session.control) session.control->m_playback_deferred = defer;
            SyncLeaderPlayback(leader_id);
            if (session.state.desktop)
                SceneRendererMacDesktopActivate(session.state.desktop, defer);
        } else if (cmd == "commit-activation") {
            session.playback_deferred = false;
            if (session.control) session.control->m_playback_deferred = false;
            if (session.state.desktop)
                SceneRendererMacDesktopCommitActivation(session.state.desktop);
        } else if (cmd == "deactivate" || cmd == "quiesce") {
            session.playback_deferred = true;
            session.deactivated = true;
            session.display_muted = true;
            if (session.control) session.control->m_playback_deferred = true;
            const bool has_live_mirrors = ! is_mirror && lit != sessions.end() &&
                                          ! lit->second.mirrors.empty();
            if (cmd == "quiesce") {
                if (session.state.desktop)
                    SceneRendererMacDesktopDeactivate(session.state.desktop, true);
                if (! is_mirror && ! has_live_mirrors && leader_wp) {
                    session.effective_muted = true;
                    leader_wp->setMuted(true);
                    session.effective_paused = true;
                    leader_wp->pause([state_ptr = &session.state]() {
                        EmitLifecycleEvent(state_ptr, "quiesced");
                    });
                } else {
                    SyncLeaderPlayback(leader_id);
                    EmitLifecycleEvent(&session.state, "quiesced");
                }
            } else {
                SyncLeaderPlayback(leader_id);
                if (session.state.desktop)
                    SceneRendererMacDesktopDeactivate(session.state.desktop, false);
            }
        } else if (is_mirror && cmd == "snapshot") {
            auto parsed = sr::ParseJson(line, { .allow_comments = true });
            if (parsed.is_err()) return;
            auto msg = parsed.unwrap();
            auto path = msg.get("path");
            auto token = msg.get("token");
            const std::string token_text =
                (token.is_some() && (*token)->is_string())
                    ? rstd::cppstd::to_string(*(*token)->as_str())
                    : std::string {};
            const std::string path_text =
                (path.is_some() && (*path)->is_string())
                    ? rstd::cppstd::to_string(*(*path)->as_str())
                    : std::string {};
            const bool ok = leader_wp != nullptr && ! path_text.empty() &&
                            mirage::WriteSceneSnapshot(path_text, leader_wp, 4.0, [leader_wp] {
                                leader_wp->requestFrame();
                            });
            EmitSnapshotDone(session.state.display, token_text, ok);
        } else if (is_mirror && cmd == "exportScriptStorage") {
            auto parsed = sr::ParseJson(line, { .allow_comments = true });
            if (parsed.is_err() || ! leader_wp) return;
            auto msg = parsed.unwrap();
            auto token = msg.get("token");
            if (token.is_none() || ! (*token)->is_string()) return;
            const std::string token_text = rstd::cppstd::to_string(*(*token)->as_str());
            const std::uint32_t display_id = session.state.display;
            leader_wp->exportScriptStorage([display_id, token_text](std::string snapshot) {
                std::lock_guard lock(LifecycleOutputMutex());
                std::cout << "{\"display\":" << display_id
                          << ",\"event\":\"script-storage\",\"token\":\"" << JsonEscaped(token_text)
                          << "\",\"values\":" << snapshot << "}\n"
                          << std::flush;
            });
        }
    };

    // The reader owns the session list. Only window setup and teardown need the main thread.
    auto route = [&](std::uint32_t display, std::string_view cmd,
                     const char* line) -> mirage::SceneControlChannel* {
        if (!display) display = options.display_id;
        auto it = sessions.find(display);
        if (cmd == "detachDisplay") {
            if (it != sessions.end()) {
                if (it->second.mirror_of.has_value()) {
                    const std::uint32_t leader_id = *it->second.mirror_of;
                    if (auto lit = sessions.find(leader_id); lit != sessions.end()) {
                        if (lit->second.wallpaper)
                            lit->second.wallpaper->removeMirrorOutput(display);
                        auto& list = lit->second.mirrors;
                        list.erase(std::remove(list.begin(), list.end(), display), list.end());
                    }
                    SceneRendererMacDesktopPerform([&] { sessions.erase(it); });
                    SyncLeaderPlayback(leader_id);
                } else {
                    std::vector<std::uint32_t> orphaned = std::move(it->second.mirrors);
                    it->second.mirrors.clear();
                    if (it->second.wallpaper) {
                        for (std::uint32_t mid : orphaned)
                            it->second.wallpaper->removeMirrorOutput(mid);
                    }
                    SceneRendererMacDesktopPerform([&] {
                        for (std::uint32_t mid : orphaned) {
                            if (auto mit = sessions.find(mid); mit != sessions.end()) {
                                mit->second.state.wallpaper = nullptr;
                                mit->second.mirror_of.reset();
                            }
                        }
                        sessions.erase(it);
                    });
                    for (std::uint32_t mid : orphaned) {
                        if (auto mit = sessions.find(mid); mit != sessions.end())
                            EmitLifecycleEvent(&mit->second.state, "renderer-error");
                    }
                }
                if (sessions.empty()) SceneRendererMacDesktopStop(nullptr);
            }
            return nullptr;
        }
        if (cmd != "attachDisplay") {
            if (it == sessions.end()) return nullptr;
            if (cmd == "frameTiming") {
                auto parsed = sr::ParseJson(line, { .allow_comments = true });
                if (parsed.is_err()) return nullptr;
                auto msg = parsed.unwrap();
                auto token = msg.get("token");
                if (token.is_none() || !(*token)->is_string()) return nullptr;
                auto key = rstd::cppstd::to_string(*(*token)->as_str());
                if (key.empty() || key.size() > 128) return nullptr;
                double fps, gpu_ms;
                const bool valid = SceneRendererMacDesktopTiming(it->second.state.desktop, &fps, &gpu_ms);
                std::lock_guard lock(LifecycleOutputMutex());
                std::cout << "{\"event\":\"frame-timing\",\"display\":" << display
                          << ",\"token\":\"" << JsonEscaped(key) << "\"";
                if (valid) std::cout << ",\"fps\":" << fps << ",\"gpuMS\":" << gpu_ms;
                std::cout << "}\n" << std::flush;
                return nullptr;
            }
            if (it->second.mirror_of.has_value()) {
                const std::uint32_t leader_id = *it->second.mirror_of;
                if (cmd == "audioSpectrum" || cmd == "resetAudioSpectrum" ||
                    cmd == "mediaStatus" || cmd == "mediaTimeline") {
                    auto lit = sessions.find(leader_id);
                    return (lit == sessions.end() || ! lit->second.control) ? nullptr
                                                                            : &*lit->second.control;
                }
                HandleDisplayControl(it->second, leader_id, /*is_mirror=*/true, cmd, line);
                return nullptr;
            }
            if (! it->second.wallpaper) return nullptr;
            if (cmd == "pause" || cmd == "resume" || cmd == "play" || cmd == "power" ||
                cmd == "fps" || cmd == "muted" || cmd == "activate" || cmd == "commit-activation" ||
                cmd == "deactivate" || cmd == "quiesce") {
                HandleDisplayControl(it->second, display, /*is_mirror=*/false, cmd, line);
                return nullptr;
            }
            return !it->second.control ? nullptr : &*it->second.control;
        }
        if (!display || it != sessions.end() || !options.deferred_show || sessions.size() >= 32)
            return nullptr;
        auto& next = sessions[display];
        next.state.display = display;
        auto settings = options;
        settings.display_id = display;
        settings.run_seconds = 0;
        settings.user_properties.clear();
        auto request = sr::ParseJson(line, { .allow_comments = false });
        bool prepared = false;
        bool mirrored = false;
        std::uint32_t mirror_leader_id = 0;
        if (request.is_ok()) {
            auto value = request.unwrap();
            if (auto props = value.get("properties"); props.is_some() && (*props)->is_string())
                settings.user_properties = rstd::cppstd::to_string(*(*props)->as_str());
            // The IPC channel can differ from the physical display during a live replacement.
            if (auto screen = value.get("screen"); screen.is_some()) {
                auto number = (*screen)->as_u64().unwrap_or(0);
                settings.display_id = number > UINT32_MAX ? 0 : static_cast<std::uint32_t>(number);
            }
            auto scale = value.get("scale");
            if (scale.is_some()) settings.render_scale = (*scale)->as_f64().unwrap_or(0);
            auto msaa = value.get("msaa");
            const auto samples = msaa.is_some() ? (*msaa)->as_u64().unwrap_or(0) : settings.msaa;
            auto metalfx = value.get("metalfx");
            auto preload = value.get("preload");
            const bool wants_mirror = [&] {
                auto m = value.get("mirror");
                return m.is_some() && (*m)->as_bool().unwrap_or(false);
            }();
            std::uint32_t preferred_leader = 0;
            if (auto ml = value.get("mirrorLeader"); ml.is_some()) {
                auto number = (*ml)->as_u64().unwrap_or(0);
                if (number > 0 && number <= UINT32_MAX)
                    preferred_leader = static_cast<std::uint32_t>(number);
            }
            if (settings.display_id && settings.render_scale >= 0.25 && settings.render_scale <= 1 &&
                (samples == 1 || samples == 2 || samples == 4 || samples == 8) &&
                (metalfx.is_none() || (*metalfx)->is_boolean()) &&
                (preload.is_none() || (*preload)->is_boolean())) {
                settings.msaa = static_cast<std::uint32_t>(samples);
                if (metalfx.is_some()) settings.metalfx = *(*metalfx)->as_bool();
                if (preload.is_some()) settings.load_from_memory = *(*preload)->as_bool();

                if (wants_mirror) {
                    std::vector<std::uint32_t> candidates;
                    if (preferred_leader != 0 && preferred_leader != display &&
                        sessions.contains(preferred_leader)) {
                        candidates.push_back(preferred_leader);
                    }
                    std::vector<std::uint32_t> others;
                    for (const auto& [sid, sess] : sessions) {
                        if (sid == display || sid == preferred_leader || sess.mirror_of.has_value() ||
                            ! sess.wallpaper) continue;
                        others.push_back(sid);
                    }
                    std::sort(others.begin(), others.end(), [&](std::uint32_t a, std::uint32_t b) {
                        const auto& sa = sessions.at(a);
                        const auto& sb = sessions.at(b);
                        const std::uint64_t area_a =
                            static_cast<std::uint64_t>(sa.render_width) * sa.render_height;
                        const std::uint64_t area_b =
                            static_cast<std::uint64_t>(sb.render_width) * sb.render_height;
                        if (area_a != area_b) return area_a > area_b;
                        return sa.max_fps > sb.max_fps;
                    });
                    candidates.insert(candidates.end(), others.begin(), others.end());
                    for (std::uint32_t candidate_id : candidates) {
                        auto& leader = sessions.at(candidate_id);
                        SceneRendererMacDesktopPerform([&] {
                            mirrored = PrepareMirror(next, leader, candidate_id, settings);
                        });
                        if (mirrored) {
                            mirror_leader_id = candidate_id;
                            prepared = true;
                            break;
                        }
                    }
                }
                if (! mirrored) {
                    SceneRendererMacDesktopPerform([&] { prepared = PrepareDesktop(next, settings, true); });
                }
            }
        }
        if (mirrored) {
            SyncLeaderPlayback(mirror_leader_id);
            if (auto lit = sessions.find(mirror_leader_id); lit != sessions.end() && lit->second.wallpaper)
                lit->second.wallpaper->requestFrame();
            return nullptr;
        }
        if (!prepared || !WaitForScene(next)) {
            EmitLifecycleEvent(&next.state, "renderer-error");
            SceneRendererMacDesktopPerform([&] { sessions.erase(display); });
        }
        return nullptr;
    };
    mirage::SceneControlReader reader(route, [] { SceneRendererMacDesktopStop(nullptr); });
    if (options.control_stdin) reader.start();
    const int ok = SceneRendererMacDesktopRun(primary.state.desktop);
    reader.stop();
    // Detach mirrors before session destructors run so no wake callback can race desktop teardown.
    for (auto& [sid, sess] : sessions) {
        if (! sess.mirror_of.has_value() && sess.wallpaper) {
            for (std::uint32_t mid : sess.mirrors) sess.wallpaper->removeMirrorOutput(mid);
            sess.mirrors.clear();
        }
    }
    for (auto& [sid, sess] : sessions) {
        if (sess.mirror_of.has_value()) {
            sess.state.wallpaper = nullptr;
            sess.mirror_of.reset();
        }
    }
    sessions.clear();
    return ok ? 0 : 1;
}
