// LunaNX-Origin: KazaR-RooT | urn:uuid:57e9877e-564c-4275-ae2a-a70f276bfbed | unit=4a7aaa68fd82f6c67b9e
// Adapted for LunaCore on 2026-11-18.
// SPDX-License-Identifier: GPL-3.0-only

#pragma once

#include "input/keyboard_relay.hpp"
#include "input/keyboard_gamepad.hpp"
#include "input/luna_input_encoder.hpp"
#include "core/i18n.hpp"
#include "core/playback_preferences.hpp"
#include "luna/luna_client.hpp"
#include "ui/game_keyboard.hpp"

#include <array>
#include <chrono>
#include <atomic>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <thread>
#include <utility>
#include <vector>

namespace lunanx
{

class LunaStreamSession
{
  public:
    struct Callbacks
    {
        std::function<bool(std::span<const std::uint8_t>, std::uint32_t)> video;
        std::function<void(std::span<const std::uint8_t>, std::uint16_t)> audio;
        std::function<void(const std::string&)> status;
        std::function<bool()> video_recovery_needed = {};
        std::function<void()> video_discontinuity = {};
    };

    struct Counters
    {
        std::uint64_t received_bytes;
        std::uint64_t video_units;
        std::uint64_t video_units_dropped;
        std::uint64_t video_rtp_packets;
        std::uint64_t video_ssrc_mismatches;
        std::uint64_t srtp_decrypt_failures;
        std::uint64_t audio_packets;
        std::uint64_t gamepad_reports;
        std::uint64_t gamepad_changes;
        int transport_rtt_ms;
        int transport_rtt_p95_ms;
        std::uint64_t rtx_recovered, nack_requested;
    };

    LunaStreamSession(const luna::LunaClient& client, luna::Game game, Callbacks callbacks);
    ~LunaStreamSession();
    void Start();
    void Stop(bool end_remote_session = false);
    void SetGamepad(const input::GamepadState& state);
    // Keyboard and mouse, from the interface thread; dropped until the game's
    // input channel is open. A key is named as a browser's KeyboardEvent.key
    // ("a", "A", "Enter", "ArrowUp", "Shift"…). Returns true when the key
    // completes Space + Escape, which leaves the game: that key is not sent.
    bool SendKey(const std::string& key, input::KeyLocation location, bool down);
    // The keys at the W, A, S and D places of the keyboard in use: each arrow
    // then also holds its key, since many PC games move only with those.
    void SetArrowMovementKeys(std::array<std::string, 4> keys);
    void SendMouseButton(int button, bool down);
    // Movement in pixels, and position in percent of the picture (0 to 100).
    void SendMouseMotion(int dx, int dy, double x_percent, double y_percent);
    // 120 per notch; positive scrolls down or to the right.
    void SendMouseWheel(int dx, int dy);
    // Lets go of every key and button still held, as when the window loses focus.
    void ReleaseKeyboardMouse();
    // A connected controller takes priority over the mouse, which stops
    // reaching the game. The keyboard stays: as a controller, the controller
    // in hand wins (PreferController); as a keyboard, its keys still go.
    void SetControllerConnected(bool connected);
    // The mouse is captured and only reports movements: when the game asks for
    // it, or, with the keyboard as a controller, once a click makes the mouse
    // its right stick.
    bool PointerRelative() const
    {
        return keyboard_as_controller_.load() ? mouse_engaged_.load() : pointer_relative_.load();
    }
    // The on-screen keyboard over the game, opened and closed with
    // L1 + L2 + R1 + R2 (LB + LT + RB + RT): what to draw, nothing while it is
    // closed. The revision changes with what it shows, to redraw it then;
    // asked each frame, it also moves the keyboard a finger holds and fills
    // the bar that shows how long it was held.
    std::optional<ui::GameKeyboardView> Keyboard() const;
    std::uint64_t KeyboardRevision();
    // The game's own mouse pointer, as Luna sends it, to show as the cursor
    // over the picture while the mouse is free (an image with every pixel
    // transparent: no pointer). Null until Luna sends one, and with the
    // keyboard and mouse as a controller. The revision changes with it.
    std::shared_ptr<const input::CursorImage> GameCursor() const;
    std::uint64_t CursorRevision() const { return cursor_revision_.load(); }
    // Fingers and clicks at (x, y) in the game's view of width × height,
    // `max_unit` as given to ui::PaintGameKeyboard. A finger lands (Down):
    // true when on the keyboard, which then has it until it lifts (Up) or the
    // system takes it (Cancel). A key types as soon as the finger lands;
    // − and + change the keyboard's size and opacity; held 3 s beside the
    // keys, the finger moves it. Its look is then saved in the settings.
    enum class KeyboardTouch { Down, Move, Up, Cancel };
    bool TouchKeyboard(KeyboardTouch phase, std::uint64_t finger, float x, float y, float width, float height,
                       float max_unit = 76);
    // « ABC » on the on-screen controller: opens or closes the keyboard as
    // L1 + L2 + R1 + R2 does. Nothing before the game shows, or with the
    // keyboard turned off in the settings.
    void ToggleKeyboard();
    // The keyboard's hint names the buttons as this controller shows them.
    void SetControllerFamily(input::ControllerFamily family) { family_.store(static_cast<int>(family)); }
    Counters Stats() const;
    bool Finished() const { return finished_.load(); }
    std::string Error() const;

  private:
    struct Connection;
    void Run();
    void Stream(Connection& connection);
    bool Wait(std::chrono::milliseconds delay) const;
    void Report(const std::string& status) const;

    const luna::LunaClient& client_;
    luna::Game game_;
    Callbacks callbacks_;
    PlaybackPreferences preferences_;
    input::DisplayRequest display_;
    // Constrained Baseline offered on 98 behind Main or High.
    bool offered_fallback_ = false;
    std::thread worker_;
    std::atomic<bool> stop_ {false};
    std::atomic<bool> finished_ {false};
    mutable std::mutex mutex_;
    std::string error_;
    std::string pending_job_id_;
    std::string session_id_;
    input::GamepadState gamepad_;
    int face_samples_ = 0;
    // Keyboard and mouse messages waiting for the network thread, under mutex_.
    struct KeyboardMouseMessage
    {
        std::vector<std::uint8_t> bytes;
        // Releases go twice: the input channel does not retransmit, and a
        // lost release would leave a key held in the game.
        bool release = false;
    };
    std::vector<KeyboardMouseMessage> keyboard_mouse_;
    input::KeyboardRelay keyboard_;
    // The keyboard as a controller, and the controller's own state, merged
    // into gamepad_ by UpdateGamepad (under mutex_).
    input::KeyboardGamepad keyboard_pad_;
    input::GamepadState controller_pad_;
    // The mouse beside the keyboard: its movements, added up, become the
    // right stick every few milliseconds; left click RT, right click LT.
    input::GamepadState mouse_pad_;
    int mouse_dx_ = 0, mouse_dy_ = 0;
    float mouse_tilt_x_ = 0, mouse_tilt_y_ = 0;
    std::chrono::steady_clock::time_point mouse_sampled_ {};
    std::atomic<bool> mouse_engaged_ {false};
    // The keyboard and the mouse act as a controller: the setting, or, in its
    // automatic mode, what the game accepts (set once Luna has described it).
    std::atomic<bool> keyboard_as_controller_ {true};
    void SampleMouseStick(std::chrono::steady_clock::time_point now);
    void UpdateGamepad();
    // The on-screen keyboard (under mutex_): while it is open, or its buttons
    // still held, the controller does not reach the game. What it types goes
    // as keys, one every few tens of milliseconds, as a person types.
    ui::GameKeyboard game_keyboard_ {UiLanguage()};
    bool keyboard_capture_ = false;
    std::atomic<std::uint64_t> keyboard_revision_ {0};
    // Open or held by a finger: KeyboardRevision then moves it on.
    std::atomic<bool> keyboard_active_ {false};
    // Called with mutex_ held, after the keyboard changed: publishes its
    // revision; returns its look when it changed, to save once unlocked.
    std::optional<ui::KeyboardLook> KeyboardChanged();
    static void SaveKeyboardLook(const ui::KeyboardLook& look);
    std::atomic<int> family_ {0};
    struct TypedEvent
    {
        std::string key;
        input::KeyLocation location = input::KeyLocation::Standard;
        bool down = true;
        // The wait before the next event.
        std::chrono::milliseconds after {30};
    };
    std::deque<TypedEvent> typed_events_;
    std::chrono::steady_clock::time_point typed_due_ {};
    void QueueTyped(const std::vector<ui::TypedKey>& typed);
    bool dpad_arrows_logged_ = false;
    std::uint32_t held_buttons_ = 0;
    int motion_dx_ = 0, motion_dy_ = 0;
    // What the mouse sensitivity left of a pixel, for the next movement.
    double mouse_rest_x_ = 0, mouse_rest_y_ = 0;
    double motion_x_ = 0, motion_y_ = 0;
    bool motion_pending_ = false;
    std::atomic<bool> input_open_ {false};
    std::atomic<bool> pointer_relative_ {false};
    std::atomic<bool> pointer_ack_ {false};
    // The pointer images Luna sent, by id, and the one to show (under mutex_).
    // A pointer named before its image arrived is asked for again.
    std::map<std::uint64_t, std::shared_ptr<const input::CursorImage>> cursors_;
    std::shared_ptr<const input::CursorImage> cursor_;
    std::atomic<std::uint64_t> cursor_revision_ {0};
    std::atomic<std::uint64_t> cursor_request_ {0};
    int cursors_logged_ = 0;
    void ReceiveCursors(input::PointerCursors cursors);
    std::atomic<bool> controller_connected_ {false};
    std::atomic<std::uint64_t> received_bytes_ {0};
    std::atomic<std::uint64_t> video_units_ {0};
    std::atomic<std::uint64_t> video_units_dropped_ {0};
    std::atomic<std::uint64_t> video_rtp_packets_ {0};
    std::atomic<std::uint64_t> video_ssrc_mismatches_ {0};
    std::atomic<std::uint64_t> srtp_decrypt_failures_ {0};
    std::atomic<std::uint64_t> audio_packets_ {0};
    std::atomic<std::uint64_t> gamepad_reports_ {0};
    std::atomic<std::uint64_t> gamepad_changes_ {0};
    std::atomic<std::uint64_t> rtx_recovered_ {0}, nack_requested_ {0};
    std::atomic<int> transport_rtt_ms_ {-1};
    std::atomic<int> transport_rtt_p95_ms_ {-1};
};

} // namespace lunanx
