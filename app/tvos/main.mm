
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>

#include "luna/amazon_auth.hpp"
#include "luna/luna_client.hpp"
#include "ui/device_qr.hpp"
#include "webrtc/luna_stream_session.hpp"
#include "video_decoder.hpp"
#include "metal_video_renderer.hpp"
#include "audio_output.hpp"
#include <utility>
#include <string>
#include <span>

#include <algorithm>
#include <cmath>
#include <atomic>
#include <memory>
#include <exception>
#include <cstdlib>
#include <stdexcept>
#include "core/app_paths.hpp"
#include "core/playback_preferences.hpp"
#include "stream/frame_smoothing_policy.hpp"
#include "stream/video_decode_worker.hpp"

using namespace lunanx::luna;

// Convertir texto C++ a NSString

static NSString *Text(const std::string &value) {
    return [NSString stringWithUTF8String:
        value.c_str()] ?: @"";
}

// Solo el llavero conserva el token; los cookies se renuevan en memoria.
static NSDictionary *SessionQuery() {
    return @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.jarturo169.lunatv.amazon",
        (__bridge id)kSecAttrAccount: @"registration-v1"
    };
}

static OSStatus SaveSession(const DeviceRegistration &r) {
    if (r.refresh_token.empty() || r.device_serial.empty() ||
        r.market_code != "es") return errSecParam;
    NSDictionary *record = @{
        @"market": Text(r.market_code),
        @"serial": Text(r.device_serial),
        @"token": Text(r.refresh_token),
        @"name": Text(r.customer_name)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:record
                                                   options:0 error:nullptr];
    if (!data) return errSecParam;
    NSDictionary *values = @{(__bridge id)kSecValueData: data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)SessionQuery(),
                                    (__bridge CFDictionaryRef)values);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *item = [SessionQuery() mutableCopy];
        item[(__bridge id)kSecValueData] = data;
        item[(__bridge id)kSecAttrAccessible] =
            (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
        status = SecItemAdd((__bridge CFDictionaryRef)item, nullptr);
    }
    return status;
}

static OSStatus LoadSession(DeviceRegistration &r) {
    NSMutableDictionary *query = [SessionQuery() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = nullptr;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess) return status;
    NSData *data = CFBridgingRelease(result);
    if (![data isKindOfClass:NSData.class]) return errSecDecode;
    id record = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
    if (![record isKindOfClass:NSDictionary.class]) return errSecDecode;
    for (NSString *key in @[@"market", @"serial", @"token", @"name"]) {
        if (![record[key] isKindOfClass:NSString.class]) return errSecDecode;
    }
    NSString *market = record[@"market"];
    NSString *serial = record[@"serial"];
    NSString *token = record[@"token"];
    NSString *name = record[@"name"];
    if (![market isEqualToString:@"es"] || !serial.length || !token.length)
        return errSecDecode;
    r.market_code = market.UTF8String;
    r.device_serial = serial.UTF8String;
    r.refresh_token = token.UTF8String;
    r.customer_name = name.UTF8String;
    r.cookies.clear();
    return errSecSuccess;
}

static OSStatus DeleteSession() {
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)SessionQuery());
    return status == errSecItemNotFound ? errSecSuccess : status;
}

static void PrepareTVStorage() {
    NSURL *cache = [NSFileManager.defaultManager
        URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    if (!cache) throw std::runtime_error("No se encuentra la carpeta Cache de tvOS");
    NSURL *dataPath = [cache URLByAppendingPathComponent:@"LunaTV" isDirectory:YES];
    if (!dataPath.fileSystemRepresentation ||
        setenv("LUNAONE_DATA_DIR", dataPath.fileSystemRepresentation, 1) != 0)
        throw std::runtime_error("No se pudo configurar el almacenamiento tvOS");
    lunanx::PrepareAppStorage();
}

// Generar imagen QR

static UIImage *CreateQR(const std::string &url) {

    const auto qr = lunanx::ui::MakeDeviceQr(url);

    if (qr.size <= 0 ||
        qr.dark.size() !=
            static_cast<size_t>(qr.size * qr.size)) {
        return nil;
    }

    const CGFloat module = 8;
    const CGFloat side = qr.size * module;

    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];

    format.scale = 1;
    format.opaque = YES;

    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc]
            initWithSize:CGSizeMake(side, side)
                  format:format];

    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {

        [UIColor.whiteColor setFill];
        UIRectFill(CGRectMake(0, 0, side, side));

        [UIColor.blackColor setFill];

        for (int y = 0; y < qr.size; y++) {
            for (int x = 0; x < qr.size; x++) {

                if (qr.dark[y * qr.size + x]) {
                    UIRectFill(CGRectMake(
                        x * module,
                        y * module,
                        module,
                        module));
                }
            }
        }
    }];
}

// Catálogo nativo de LunaTV. Las peticiones se realizan fuera del hilo de UI.
static UILabel *CatalogLabel(NSString *text, CGFloat size, BOOL bold) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    label.textColor = UIColor.whiteColor;
    label.numberOfLines = 0;
    return label;
}

// Preferencias pequeñas y no sensibles: sobreviven a la limpieza de Caches.
// El motor original recibe una copia en su fichero de preferencias al arrancar.
static NSString *const TVHeightKey = @"LunaTV.video.height";
static NSString *const TVFpsKey = @"LunaTV.video.fps";
static NSString *const TVMbpsKey = @"LunaTV.video.mbps";
static NSString *const TVStatsKey = @"LunaTV.video.stats";
static NSString *const TVRenderKey = @"LunaTV.video.render";
static NSString *const TVSmoothingKey = @"LunaTV.video.smoothing";

static int TVChoice(NSString *key, int fallback, NSArray<NSNumber *> *allowed) {
    NSInteger value = [NSUserDefaults.standardUserDefaults integerForKey:key];
    return [allowed containsObject:@(value)] ? static_cast<int>(value) : fallback;
}

static lunanx::PlaybackPreferences TVPreferences() {
    lunanx::PlaybackPreferences prefs;
    prefs.height = TVChoice(TVHeightKey, 1080, @[@720,@1080]);
    prefs.fps = TVChoice(TVFpsKey, 60, @[@30,@60]);
    prefs.mbps = TVChoice(TVMbpsKey, 20, @[@5,@10,@15,@20,@25]);
    prefs.automatic = false;
    prefs.profile = lunanx::QualityProfile::None;
    // These are explicit opt-in presets; the existing 20 Mb/s mode stays automatic.
    prefs.priority = prefs.height == 1080 && prefs.fps == 60 && prefs.mbps == 10
        ? lunanx::PlaybackPriority::Stable
        : prefs.height == 1080 && prefs.fps == 60 && prefs.mbps == 25
            ? lunanx::PlaybackPriority::Maximum : lunanx::PlaybackPriority::Automatic;
    prefs.virtual_keyboard = false; // Aún no dibujamos el teclado del motor en tvOS.
    return prefs;
}

static NSString *TVQualityLabel(const lunanx::PlaybackPreferences &prefs) {
    return [NSString stringWithFormat:@"%dp · %d FPS · máx. %d Mb/s", prefs.height, prefs.fps, prefs.mbps];
}

// Local GPU rendering is independent of the quality negotiated with Amazon.
enum class TVRenderMode { Performance = 1, Native = 2, Sharper = 3, MaximumPerformance = 4 };
static TVRenderMode TVRenderPreference() {
    return static_cast<TVRenderMode>(TVChoice(TVRenderKey, 1, @[@1,@2,@3,@4]));
}
static NSString *TVRenderLabel(TVRenderMode mode) {
    switch (mode) {
        case TVRenderMode::Performance: return @"Rendimiento (máx. 1080p)";
        case TVRenderMode::Native: return @"Resolución nativa";
        case TVRenderMode::Sharper: return @"Nitidez (máx. 1080p)";
        case TVRenderMode::MaximumPerformance: return @"Máximo rendimiento (máx. 720p)";
    }
    return @"Rendimiento";
}
static float TVSharpen(TVRenderMode mode) {
    return mode == TVRenderMode::Sharper ? 0.35f : 0.0f;
}
static void TVShowSettings(UIViewController *presenter, void (^didChange)(void) = nil) {
    const auto prefs = TVPreferences();
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Ajustes de streaming"
        message:[NSString stringWithFormat:@"%@\nLos cambios se aplican a la próxima partida. Amazon puede negociar una calidad inferior.", TVQualityLabel(prefs)]
        preferredStyle:UIAlertControllerStyleAlert];
    // Presets explícitos: resolución, FPS y techo de bitrate.
    struct Preset { NSString * __unsafe_unretained name; int height; int fps; int mbps; };
    const Preset presets[] = {
        {@"Ahorro · 720p / 30 FPS / 5 Mb/s",720,30,5},
        {@"Equilibrado · 720p / 60 FPS / 10 Mb/s",720,60,10},
        {@"1080p / 30 FPS / 10 Mb/s",1080,30,10},
        {@"Fluidez · 1080p / 60 FPS / 10 Mb/s",1080,60,10},
        {@"Alta · 1080p / 60 FPS / 20 Mb/s",1080,60,20},
        {@"Máxima calidad · 1080p / 60 FPS / 25 Mb/s",1080,60,25}
    };
    for (const auto &preset : presets) {
        const int height = preset.height, fps = preset.fps, mbps = preset.mbps;
        NSString *label = preset.name;
        if (height == prefs.height && fps == prefs.fps && mbps == prefs.mbps)
            label = [label stringByAppendingString:@" ✓"];
        [alert addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                [defaults setInteger:height forKey:TVHeightKey];
                [defaults setInteger:fps forKey:TVFpsKey];
                [defaults setInteger:mbps forKey:TVMbpsKey];
                if (didChange) didChange();
            }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cerrar" style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

// Reproductor nativo de tvOS. El cliente vive tanto como la sesión.
namespace {
enum class TVLaunchPhase { Checking, Regions, Requesting, Queued, Connecting };
// At most one retained original (only while the optional effect is enabled).
// Its pending flag means a synthetic picture was submitted first; show the
// original on the next free tick, unless a newer real picture is available.
struct TVFrameHistory {
    TVFrameHistory() = default;
    TVFrameHistory(const TVFrameHistory&) = delete;
    TVFrameHistory& operator=(const TVFrameHistory&) = delete;
    CVPixelBufferRef previous = nullptr;
    bool pending = false;
    ~TVFrameHistory() { Reset(); }
    void Reset() {
        if (previous) CVPixelBufferRelease(previous);
        previous = nullptr;
        pending = false;
    }
    void Remember(CVPixelBufferRef image, bool synthetic) {
        CVPixelBufferRetain(image);
        Reset();
        previous = image;
        pending = synthetic;
    }
};
struct TVPlayback {
    std::atomic<TVLaunchPhase> phase {TVLaunchPhase::Checking};
    std::atomic<int> queuePosition {0};
    std::shared_ptr<LunaClient> client;
    lunaone::apple::VideoDecoder video;
    lunaone::apple::AudioOutput audio;
    lunaone::stream::VideoDecodeWorker decodeWorker;
    lunanx::LunaStreamSession stream;

    TVPlayback(std::shared_ptr<LunaClient> c, const Game &game, bool buffered)
        : client(std::move(c)),
          video({}, lunaone::apple::VideoDecoder::Mode::Asynchronous,
                    lunaone::apple::VideoDecoder::Acceleration::Hardware,
                    buffered ? lunaone::apple::VideoDecoder::Presentation::Buffered :
                               lunaone::apple::VideoDecoder::Presentation::Latest), audio(),
          decodeWorker([this](std::span<const std::uint8_t> bytes, std::uint32_t timestamp, bool recover) {
              @autoreleasepool {
                  if (recover) video.RequireKeyframe();
                  // A short burst need not reset a healthy asynchronous decoder.
                  // Only the decode thread waits, never the network thread.
                  const auto end = std::chrono::steady_clock::now() + std::chrono::milliseconds(20);
                  while (video.PendingFrames() >= 4 && std::chrono::steady_clock::now() < end)
                      std::this_thread::sleep_for(std::chrono::milliseconds(1));
                  return video.Submit(bytes, timestamp);
              }
          }),
          stream(*client, game, {
              [this](std::span<const std::uint8_t> bytes, std::uint32_t timestamp) {
                  return decodeWorker.Enqueue(bytes, timestamp);
              },
              [this](std::span<const std::uint8_t> bytes, std::uint16_t sequence) {
                  audio.Submit(bytes, sequence);
              },
              [this](const std::string &status) {
                  // Solo estados conocidos: nunca mostrar URLs, tokens o respuestas HTTP.
                  if (status.starts_with("Checking Luna")) phase.store(TVLaunchPhase::Checking);
                  else if (status.starts_with("Preparing WebRTC") || status.starts_with("Nearest Luna region"))
                      phase.store(TVLaunchPhase::Regions);
                  else if (status.starts_with("Requesting a Luna")) phase.store(TVLaunchPhase::Requesting);
                  else if (status.starts_with("Luna queue position ")) {
                      int position = 0;
                      try { position = std::stoi(status.substr(20)); } catch (...) {}
                      queuePosition.store(std::max(0, position));
                      phase.store(TVLaunchPhase::Queued);
                  } else if (status.starts_with("Connecting to Luna") || status.starts_with("WebRTC "))
                      phase.store(TVLaunchPhase::Connecting);
              },
              [this] { return decodeWorker.TakeKeyframeRequest(); },
              [this] { decodeWorker.Discontinuity(); }
          }) {}
};

// Mando físico: el protocolo de Luna utiliza la disposición XInput.
static GCController *TVActiveGamepad(GCController *previous) {
    if (previous.extendedGamepad && [GCController.controllers containsObject:previous])
        return previous;
    GCController *current = GCController.current;
    if (current.extendedGamepad && [GCController.controllers containsObject:current]) return current;
    for (GCController *controller in GCController.controllers)
        if (controller.extendedGamepad) return controller;
    return nil;
}

static lunanx::input::GamepadState TVReadGamepad(GCExtendedGamepad *pad) {
    using namespace lunanx::input;
    GamepadState state;
    if (!pad) return state;
    const struct { GCControllerButtonInput *button; XInputButton mask; } buttons[] = {
        {pad.buttonA, kA}, {pad.buttonB, kB}, {pad.buttonX, kX}, {pad.buttonY, kY},
        {pad.dpad.up, kDpadUp}, {pad.dpad.down, kDpadDown},
        {pad.dpad.left, kDpadLeft}, {pad.dpad.right, kDpadRight},
        {pad.leftShoulder, kLeftShoulder}, {pad.rightShoulder, kRightShoulder},
        {pad.leftThumbstickButton, kLeftThumb}, {pad.rightThumbstickButton, kRightThumb},
        {pad.buttonMenu, kStart}, {pad.buttonOptions, kBack}
    };
    for (const auto &item : buttons)
        if (item.button.isPressed) state.buttons |= item.mask;
    state.left_x = AxisToXInput(pad.leftThumbstick.xAxis.value);
    state.left_y = AxisToXInput(pad.leftThumbstick.yAxis.value);
    state.right_x = AxisToXInput(pad.rightThumbstick.xAxis.value);
    state.right_y = AxisToXInput(pad.rightThumbstick.yAxis.value);
    state.left_trigger = static_cast<std::uint8_t>(std::lround(255.0f * std::clamp(pad.leftTrigger.value, 0.0f, 1.0f)));
    state.right_trigger = static_cast<std::uint8_t>(std::lround(255.0f * std::clamp(pad.rightTrigger.value, 0.0f, 1.0f)));
    return state;
}

// No mostrar respuestas HTTP completas, que podrían contener credenciales.
static NSString *TVStreamError(const std::string &error) {
    if (error.empty()) return @"La transmisión ha finalizado.";
    if (error.find("parental PIN") != std::string::npos)
        return @"Amazon requiere el PIN parental. No se puede iniciar este juego desde LunaTV.";
    if (error.find("permission to launch") != std::string::npos)
        return @"Amazon no ha autorizado el inicio del juego. Comprueba su disponibilidad en tu cuenta.";
    if (error.find("provisioning timed out") != std::string::npos)
        return @"Amazon no ha asignado una partida a tiempo. Vuelve al catálogo y reintenta.";
    if (error.find("declined the session") != std::string::npos)
        return @"Amazon ha rechazado el inicio de la partida. Comprueba el acceso al juego.";
    if (error.find("media connection stopped") != std::string::npos)
        return @"Se ha perdido la conexión de vídeo con Amazon Luna. Vuelve a conectar.";
    if (error.find("media callback failed") != std::string::npos)
        return @"Error al procesar el vídeo o el audio recibido.";
    if (error.find("WebRTC") != std::string::npos)
        return @"No se pudo establecer la conexión WebRTC.";
    if (error.find("audio") != std::string::npos)
        return @"No se pudo iniciar o mantener la salida de audio.";
    return @"No se pudo mantener la partida con Amazon Luna. Vuelve al catálogo y reintenta.";
}
}

@interface LunaTVPlayerController : GCEventViewController
- (instancetype)initWithClient:(const std::shared_ptr<LunaClient> &)client
                          game:(const Game &)game;
@end

@implementation LunaTVPlayerController {
    std::shared_ptr<LunaClient> _playerClient;
    Game _game;
    std::shared_ptr<TVPlayback> _playback;
    std::unique_ptr<lunaone::apple::MetalVideoRenderer> _renderer;
    CADisplayLink *_displayLink;
    UIStackView *_panel;
    UILabel *_playerStatus;
    UIButton *_exitButton;
    BOOL _started;
    BOOL _stopping;
    BOOL _dismissOnStop;
    BOOL _audioActive;
    BOOL _idleTimerChanged;
    BOOL _previousIdleTimer;
    NSUInteger _renderFailures;
    CFTimeInterval _startedAt;
    CFTimeInterval _lastFrameAt;
    CFTimeInterval _phaseAt;
    TVLaunchPhase _lastPhase;
    GCController *_gamepad;
    void (^_oldPadHandler)(GCExtendedGamepad *, GCControllerElement *);
    dispatch_queue_t _oldPadQueue;
    BOOL _capturingGamepad;
    BOOL _menuOpen;
    BOOL _waitForNeutral;
    UIButton *_resumeButton;
    UIButton *_statsButton;
    UIButton *_qualityButton;
    UIButton *_renderButton;
    UIButton *_smoothingButton;
    UILabel *_menuNote;
    UIStackView *_gameMenu;
    UIView *_menuBackdrop;
    UILabel *_statsLabel;
    lunanx::PlaybackPreferences _requestedPrefs;
    CFTimeInterval _statsAt;
    std::uint64_t _statsBytes;
    std::uint64_t _shownFrames;
    std::uint64_t _statsFrames;
    std::uint64_t _statsReceived;
    std::uint64_t _statsDecoded;
    std::uint64_t _statsPresented;
    std::uint64_t _statsInterpolated;
    std::uint64_t _statsTicks;
    std::uint64_t _displayTicks;
    std::uint64_t _gpuBusyTicks;
    std::uint64_t _statsGpuBusyTicks;
    std::uint64_t _statsEmptyPolls;
    std::uint64_t _statsPrimeWaits;
    std::uint64_t _statsOverflow;
    std::uint64_t _statsExpired;
    std::uint64_t _statsRejectedPTS;
    std::uint64_t _statsLongGaps;
    bool _smoothingEnabled;
    TVFrameHistory _frameHistory;
    lunanx::video::FrameSmoothingPolicy _smoothingPolicy;
    double _renderSubmitMs;
    double _renderSubmitPeakMs;
    std::uint64_t _renderSamples;
    int _videoWidth;
    int _videoHeight;
}
- (instancetype)initWithClient:(const std::shared_ptr<LunaClient> &)client game:(const Game &)game {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _playerClient = client;
        _game = game;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = UIColor.blackColor;
    self.controllerUserInteractionEnabled = YES;
    UILabel *title = CatalogLabel(Text(_game.title), 58, YES);
    title.textAlignment = NSTextAlignmentCenter;
    _playerStatus = CatalogLabel(@"Preparando partida…", 32, NO);
    _playerStatus.textAlignment = NSTextAlignmentCenter;
    _exitButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = @"Volver al catálogo";
    _exitButton.configuration = cfg;
    [_exitButton addTarget:self action:@selector(closePlayer) forControlEvents:UIControlEventPrimaryActionTriggered];
    _panel = [[UIStackView alloc] initWithArrangedSubviews:@[title, _playerStatus, _exitButton]];
    _panel.axis = UILayoutConstraintAxisVertical;
    _panel.alignment = UIStackViewAlignmentCenter;
    _panel.spacing = 36;
    _panel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_panel];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_panel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [_panel.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [_panel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-100],
        [_exitButton.widthAnchor constraintEqualToConstant:480],
        [_exitButton.heightAnchor constraintEqualToConstant:88]
    ]];
    _menuBackdrop = [[UIView alloc] init];
    _menuBackdrop.backgroundColor = [UIColor colorWithWhite:0.02 alpha:0.94];
    _menuBackdrop.translatesAutoresizingMaskIntoConstraints = NO;
    _menuBackdrop.hidden = YES;
    [self.view addSubview:_menuBackdrop];
    UILabel *menuTitle = CatalogLabel(@"Menú de partida", 52, YES);
    menuTitle.textAlignment = NSTextAlignmentCenter;
    _menuNote = CatalogLabel(@"", 26, NO);
    _menuNote.textAlignment = NSTextAlignmentCenter;
    _resumeButton = [self gameMenuButton:@"Continuar partida" action:@selector(resumeGame)];
    _statsButton = [self gameMenuButton:@"Estadísticas" action:@selector(toggleStats)];
    _qualityButton = [self gameMenuButton:@"Ajustes de calidad" action:@selector(openGameSettings)];
    _renderButton = [self gameMenuButton:@"Renderizado Metal" action:@selector(openRenderSettings)];
    _smoothingEnabled = [NSUserDefaults.standardUserDefaults boolForKey:TVSmoothingKey];
    _smoothingButton = [self gameMenuButton:@"Suavizado FPS" action:@selector(toggleFrameSmoothing)];
    UIButton *leave = [self gameMenuButton:@"Finalizar partida" action:@selector(closePlayer)];
    _gameMenu = [[UIStackView alloc] initWithArrangedSubviews:@[menuTitle,_menuNote,_resumeButton,_statsButton,_qualityButton,_renderButton,_smoothingButton,leave]];
    [self updateMenuState];
    _gameMenu.axis = UILayoutConstraintAxisVertical;
    _gameMenu.alignment = UIStackViewAlignmentFill;
    _gameMenu.spacing = 17;
    _gameMenu.translatesAutoresizingMaskIntoConstraints = NO;
    [_menuBackdrop addSubview:_gameMenu];
    [NSLayoutConstraint activateConstraints:@[
        [_menuBackdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_menuBackdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_menuBackdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_menuBackdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_gameMenu.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [_gameMenu.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [_gameMenu.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-100],
        [_gameMenu.widthAnchor constraintEqualToConstant:960]
    ]];
    _statsLabel = CatalogLabel(@"", 24, NO);
    _statsLabel.font = [UIFont monospacedDigitSystemFontOfSize:24 weight:UIFontWeightMedium];
    _statsLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    _statsLabel.textAlignment = NSTextAlignmentCenter;
    _statsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statsLabel.hidden = YES;
    [self.view addSubview:_statsLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_statsLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [_statsLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [_statsLabel.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-24]
    ]];
    UITapGestureRecognizer *back = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(gameBackPressed)];
    back.allowedPressTypes = @[@(UIPressTypeMenu)];
    [self.view addGestureRecognizer:back];
}
- (UIButton *)gameMenuButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    button.configuration = cfg;
    // Explicit, contrasting states for both focus and persistent selection.
    button.configurationUpdateHandler = ^(UIButton *item) {
        UIButtonConfiguration *current = item.configuration;
        const BOOL focused = item.isFocused || item.isHighlighted;
        const BOOL selected = item.isSelected;
        UIColor *green = [UIColor colorWithRed:0.22 green:0.84 blue:0.56 alpha:1];
        UIColor *fill = focused ? (selected ? green : UIColor.whiteColor) :
            (selected ? [UIColor colorWithRed:0.10 green:0.28 blue:0.21 alpha:1] :
                        [UIColor colorWithWhite:0.16 alpha:1]);
        current.baseForegroundColor = focused ? UIColor.blackColor : UIColor.whiteColor;
        current.baseBackgroundColor = fill;
        UIBackgroundConfiguration *background = [UIBackgroundConfiguration clearConfiguration];
        background.backgroundColor = fill;
        background.cornerRadius = 12;
        background.strokeWidth = focused ? 4 : 2;
        background.strokeColor = focused ? [UIColor colorWithRed:0.26 green:0.63 blue:1 alpha:1] :
            (selected ? green : [UIColor colorWithWhite:0.32 alpha:1]);
        current.background = background;
        item.configuration = current;
    };
    [button addTarget:self action:action forControlEvents:UIControlEventPrimaryActionTriggered];
    [button.heightAnchor constraintEqualToConstant:74].active = YES;
    [button setNeedsUpdateConfiguration];
    return button;
}
- (void)updateMenuState {
    const BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:TVStatsKey];
    _statsButton.selected = enabled;
    UIButtonConfiguration *statsCfg = _statsButton.configuration;
    statsCfg.title = enabled ? @"Estadísticas: ACTIVADAS ✓" : @"Estadísticas: DESACTIVADAS";
    _statsButton.configuration = statsCfg;
    [_statsButton setNeedsUpdateConfiguration];
    const auto next = TVPreferences();
    const auto active = _started ? _requestedPrefs : next;
    const bool pending = next.height != active.height || next.fps != active.fps || next.mbps != active.mbps;
    _menuNote.text = pending
        ? [NSString stringWithFormat:@"Perfil de esta partida: %@\nPróxima partida: %@", TVQualityLabel(active), TVQualityLabel(next)]
        : [NSString stringWithFormat:@"Perfil de esta partida: %@\nLa partida sigue activa en Amazon.", TVQualityLabel(active)];
    UIButtonConfiguration *qualityCfg = _qualityButton.configuration;
    qualityCfg.title = pending ? @"Ajustes de calidad • cambio pendiente" : @"Ajustes de calidad";
    _qualityButton.configuration = qualityCfg;
    [_qualityButton setNeedsUpdateConfiguration];
    UIButtonConfiguration *renderCfg = _renderButton.configuration;
    renderCfg.title = [NSString stringWithFormat:@"Metal: %@", TVRenderLabel(TVRenderPreference())];
    _renderButton.configuration = renderCfg;
    [_renderButton setNeedsUpdateConfiguration];
    const bool available = !_renderer || _renderer->SupportsInterpolation();
    _smoothingButton.enabled = available;
    _smoothingButton.selected = available && _smoothingEnabled;
    UIButtonConfiguration *smoothCfg = _smoothingButton.configuration;
    smoothCfg.title = !available ? @"Suavizado FPS: no disponible" :
        _smoothingEnabled ? @"Suavizado FPS: ACTIVADO ✓ (experimental)" :
                            @"Suavizado FPS: DESACTIVADO (baja latencia)";
    _smoothingButton.configuration = smoothCfg;
    [_smoothingButton setNeedsUpdateConfiguration];
}
- (void)gameBackPressed {
    if (self.presentedViewController) return;
    if (_menuOpen) {
        [self resumeGame];
    } else if (_playback && !_stopping && _lastFrameAt > 0) {
        [self showGameMenu];
    } else {
        [self closePlayer];
    }
}
- (void)showGameMenu {
    if (!_playback || _stopping || _menuOpen) return;
    _menuOpen = YES;
    _frameHistory.Reset();
    _smoothingPolicy.Reset();
    _playback->stream.SetGamepad(lunanx::input::GamepadState{});
    [self setGamepadCapture:NO];
    _menuBackdrop.hidden = NO;
    _statsLabel.hidden = YES;
    [self updateMenuState];
    [self setNeedsFocusUpdate];
    [self updateFocusIfNeeded];
}
- (void)resumeGame {
    if (!_menuOpen || _stopping) return;
    _menuOpen = NO;
    _waitForNeutral = YES;
    _menuBackdrop.hidden = YES;
    _statsLabel.hidden = ![NSUserDefaults.standardUserDefaults boolForKey:TVStatsKey] || _lastFrameAt == 0;
    [self updateGamepad];
}
- (void)toggleStats {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL enabled = ![defaults boolForKey:TVStatsKey];
    [defaults setBool:enabled forKey:TVStatsKey];
    _statsLabel.hidden = !enabled || _menuOpen || _lastFrameAt == 0;
    [self updateMenuState];
}
- (void)openGameSettings {
    __weak LunaTVPlayerController *weakSelf = self;
    TVShowSettings(self, ^{ [weakSelf updateMenuState]; });
}
- (void)toggleFrameSmoothing {
    if (!_renderer || !_renderer->SupportsInterpolation()) return;
    if (_smoothingEnabled) {
        _smoothingEnabled = false;
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:TVSmoothingKey];
        _frameHistory.Reset();
        _smoothingPolicy.Reset();
        [self updateMenuState];
        return;
    }
    // The effect can cost an extra refresh of latency and can produce ghosting.
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Suavizado FPS experimental"
        message:@"Mezcla imágenes consecutivas para generar fotogramas intermedios cuando hay tiempo libre en la GPU. Puede añadir retraso o imágenes dobles; no aumenta los FPS reales de Amazon. Se pausa si falta rendimiento."
        preferredStyle:UIAlertControllerStyleAlert];
    __weak LunaTVPlayerController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Activar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        LunaTVPlayerController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_smoothingEnabled = true;
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:TVSmoothingKey];
        strongSelf->_frameHistory.Reset();
        strongSelf->_smoothingPolicy.Reset();
        [strongSelf updateMenuState];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)openRenderSettings {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Renderizado Metal"
        message:@"El cambio es inmediato. Máximo rendimiento limita el dibujo local a 720p; Rendimiento y Nitidez, a 1080p. Nativo usa la resolución de la pantalla. No modifica lo recibido de Amazon."
        preferredStyle:UIAlertControllerStyleAlert];
    const TVRenderMode modes[] = {TVRenderMode::MaximumPerformance, TVRenderMode::Performance, TVRenderMode::Native, TVRenderMode::Sharper};
    const auto active = TVRenderPreference();
    __weak LunaTVPlayerController *weakSelf = self;
    for (const auto mode : modes) {
        NSString *title = TVRenderLabel(mode);
        if (mode == active) title = [title stringByAppendingString:@" ✓"];
        [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setInteger:static_cast<int>(mode) forKey:TVRenderKey];
            [weakSelf applyRendererSettings];
            [weakSelf updateMenuState];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cerrar" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)applyRendererSettings {
    if (!_renderer) return;
    const auto mode = TVRenderPreference();
    const CGFloat scale = self.view.window ? self.view.window.screen.scale : 1.0;
    const CGSize maximum = mode == TVRenderMode::Native ? CGSizeZero :
        mode == TVRenderMode::MaximumPerformance ? CGSizeMake(1280, 720) : CGSizeMake(1920, 1080);
    _renderer->SetMaximumDrawableSize(maximum);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _renderer->Layer().frame = self.view.bounds;
    _renderer->Layer().contentsScale = scale;
    [CATransaction commit];
    _renderer->SetSharpen(TVSharpen(mode));
}
- (NSArray<id<UIFocusEnvironment>> *)preferredFocusEnvironments {
    if (_menuOpen) return @[_resumeButton];
    if (_panel && !_panel.hidden) return @[_exitButton];
    return [super preferredFocusEnvironments];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self applyRendererSettings];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_started) return;
    _started = YES;
    try {
        PrepareTVStorage();
        _requestedPrefs = TVPreferences();
        if (!lunanx::SavePlaybackPreferences(_requestedPrefs))
            throw std::runtime_error("playback preferences unavailable");
        _renderer = lunaone::apple::MetalVideoRenderer::Create({0.0f, TVSharpen(TVRenderPreference()), false});
        if (!_renderer) throw std::runtime_error("Metal unavailable");
        [self updateMenuState];
        [self.view.layer insertSublayer:_renderer->Layer() atIndex:0];
        [self viewDidLayoutSubviews];
        NSError *audioError = nil;
        AVAudioSession *audioSession = AVAudioSession.sharedInstance;
        if (![audioSession setCategory:AVAudioSessionCategoryPlayback error:&audioError] ||
            ![audioSession setActive:YES error:&audioError]) {
            throw std::runtime_error("audio session unavailable");
        }
        _audioActive = YES;
        _previousIdleTimer = UIApplication.sharedApplication.idleTimerDisabled;
        UIApplication.sharedApplication.idleTimerDisabled = YES;
        _idleTimerChanged = YES;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(audioInterrupted:) name:AVAudioSessionInterruptionNotification object:audioSession];
        _playback = std::make_shared<TVPlayback>(_playerClient, _game, _requestedPrefs.fps >= 50);
        _playerStatus.text = @"Conectando con Amazon Luna… Pulsa Atrás para cancelar.";
        _startedAt = CACurrentMediaTime();
        _phaseAt = _startedAt;
        _lastPhase = TVLaunchPhase::Checking;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(gamepadConnectionsChanged:) name:GCControllerDidConnectNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(gamepadConnectionsChanged:) name:GCControllerDidDisconnectNotification object:nil];
        _playback->stream.Start();
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(renderFrame:)];
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
        [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } catch (const std::exception &error) {
        NSString *message = std::string(error.what()) == "Metal unavailable"
            ? @"No se pudo iniciar el renderizador Metal."
            : std::string(error.what()) == "playback preferences unavailable"
                ? @"No se pudieron guardar los ajustes de reproducción." : TVStreamError(error.what());
        [self stopPlaybackWithMessage:message dismiss:NO];
    } catch (...) {
        [self stopPlaybackWithMessage:@"Error al preparar el reproductor." dismiss:NO];
    }
}
// UIKit controla los menús; GameController controla el juego.
- (void)setGamepadCapture:(BOOL)capture {
    if (_capturingGamepad == capture) return;
    _capturingGamepad = capture;
    self.controllerUserInteractionEnabled = !capture;
    UIViewController *root = self.view.window.rootViewController;
    if ([root isKindOfClass:GCEventViewController.class])
        ((GCEventViewController *)root).controllerUserInteractionEnabled = !capture;
}

- (void)detachGamepad {
    if (_gamepad) {
        _gamepad.extendedGamepad.valueChangedHandler = _oldPadHandler;
        if (_oldPadQueue) _gamepad.handlerQueue = _oldPadQueue;
    }
    _oldPadHandler = nil;
    _oldPadQueue = nil;
    _gamepad = nil;
}
- (void)gamepadConnectionsChanged:(NSNotification *)notification {
    (void)notification;
    __weak LunaTVPlayerController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf updateGamepad]; });
}
- (BOOL)updateGamepad {
    if (!_playback || _stopping || _lastFrameAt == 0) return YES;
    GCController *controller = TVActiveGamepad(_gamepad);
    if (controller != _gamepad) {
        _playback->stream.SetGamepad(lunanx::input::GamepadState{});
        [self detachGamepad];
        _gamepad = controller;
        if (controller) {
            _oldPadQueue = controller.handlerQueue;
            _oldPadHandler = controller.extendedGamepad.valueChangedHandler;
            controller.handlerQueue = dispatch_get_main_queue();
            __weak LunaTVPlayerController *weakSelf = self;
            controller.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *pad, GCControllerElement *element) {
                (void)pad; (void)element;
                [weakSelf updateGamepad];
            };
        }
        _playback->stream.SetControllerConnected(controller != nil);
    }
    if (_menuOpen) {
        [self setGamepadCapture:NO];
        return YES;
    }
    [self setGamepadCapture:controller != nil];
    if (!controller) { _waitForNeutral = NO; return YES; }
    const auto state = TVReadGamepad(controller.extendedGamepad);
    // Evita que el botón usado para continuar llegue al juego todavía pulsado.
    if (_waitForNeutral) {
        if (state.buttons == 0 && state.left_trigger < 16 && state.right_trigger < 16 &&
            std::abs((int)state.left_x) < 4000 && std::abs((int)state.left_y) < 4000 &&
            std::abs((int)state.right_x) < 4000 && std::abs((int)state.right_y) < 4000)
            _waitForNeutral = NO;
        return YES;
    }
    // L3 + R3 + RB/R1 abre el menú local.
    if (lunanx::input::ExitStreamChord(state)) {
        [self showGameMenu];
        return YES;
    }
    _playback->stream.SetGamepad(state);
    return YES;
}

- (void)renderFrame:(CADisplayLink *)link {
    if (!_playback || _stopping) return;
    ++_displayTicks;
    if (_playback->stream.Finished()) {
        [self stopPlaybackWithMessage:TVStreamError(_playback->stream.Error()) dismiss:NO];
        return;
    }
    const auto tick = CACurrentMediaTime();
    const bool smoothing = _smoothingEnabled && !_menuOpen && _renderer && _renderer->SupportsInterpolation();
    if (smoothing)
        _smoothingPolicy.Tick(tick);
    else if (_frameHistory.previous) {
        _frameHistory.Reset();
        _smoothingPolicy.Reset();
    }

    // Do not block the UI thread or accumulate GPU work behind a slow frame.
    // The decoder retains a bounded queue (60 FPS) or the latest picture.
    if (_renderer && !_renderer->CanRenderNow()) {
        ++_gpuBusyTicks;
        if (smoothing) _smoothingPolicy.Busy(tick);
    } else {
        const double lead = std::clamp((link.targetTimestamp - CACurrentMediaTime()) * 1000.0, 0.0, 35.0);
        CVPixelBufferRef image = _playback->video.TakeFrame(lead);
        const bool fresh = image != nullptr;
        bool attemptBlend = false;
        if (fresh && smoothing) {
            const bool spareTick = _smoothingPolicy.NewFrame(tick);
            attemptBlend = spareTick && _frameHistory.previous && !_frameHistory.pending;
        } else if (!fresh && smoothing && _frameHistory.pending && _frameHistory.previous) {
            // Complete the previous synthetic/real pair, but favor the
            // newest real picture if one has arrived in the meantime.
            image = CVPixelBufferRetain(_frameHistory.previous);
        }
        if (image) {
            _videoWidth = static_cast<int>(CVPixelBufferGetWidth(image));
            _videoHeight = static_cast<int>(CVPixelBufferGetHeight(image));
            const auto submitStart = CACurrentMediaTime();
            bool synthetic = false;
            const bool rendered = _renderer && _renderer->Render(image,
                attemptBlend ? _frameHistory.previous : nullptr, &synthetic);
            const double submitMs = (CACurrentMediaTime() - submitStart) * 1000.0;
            _renderSubmitMs += submitMs;
            _renderSubmitPeakMs = std::max(_renderSubmitPeakMs, submitMs);
            ++_renderSamples;
            if (smoothing) {
                _smoothingPolicy.Submit(submitMs, CACurrentMediaTime());
                if (fresh && rendered)
                    _frameHistory.Remember(image, synthetic);
                else if (fresh) {
                    _frameHistory.Reset();
                    _smoothingPolicy.Busy(tick);
                } else {
                    _frameHistory.pending = false;
                }
            }
            CVPixelBufferRelease(image);
            if (rendered) {
                ++_shownFrames;
                _renderFailures = 0;
                const bool firstPicture = _lastFrameAt == 0;
                _lastFrameAt = CACurrentMediaTime();
                if (firstPicture) [self updateGamepad];
                _panel.hidden = YES;
            } else if (++_renderFailures >= 60) {
                [self stopPlaybackWithMessage:@"Metal no ha podido mostrar el vídeo." dismiss:NO];
                return;
            }
        }
    }
    const CFTimeInterval now = CACurrentMediaTime();
    [self updateStreamStats:now];
    if (_lastFrameAt > 0 && now - _lastFrameAt > 15) {
        [self stopPlaybackWithMessage:@"La imagen se ha interrumpido. Vuelve a conectar." dismiss:NO];
    } else if (_lastFrameAt == 0) {
        const auto phase = _playback->phase.load();
        if (phase != _lastPhase) { _lastPhase = phase; _phaseAt = now; }
        NSString *status = nil;
        switch (phase) {
            case TVLaunchPhase::Checking: status = @"Comprobando acceso al juego…"; break;
            case TVLaunchPhase::Regions: status = @"Preparando conexión y buscando servidor…"; break;
            case TVLaunchPhase::Requesting: status = @"Solicitando una partida a Amazon…"; break;
            case TVLaunchPhase::Queued: {
                int position = _playback->queuePosition.load();
                status = position > 0 ? [NSString stringWithFormat:@"En cola de Amazon · posición %d",position]
                                      : @"Esperando un servidor de Amazon…";
                break;
            }
            case TVLaunchPhase::Connecting: status = @"Conectando el vídeo y el sonido…"; break;
        }
        if (status && ![_playerStatus.text isEqualToString:status]) _playerStatus.text = status;
        // El motor admite hasta 15 minutos de espera en la cola de Luna.
        const bool waitingForServer = phase == TVLaunchPhase::Requesting || phase == TVLaunchPhase::Queued;
        if ((!waitingForServer && now - _phaseAt > 180) || now - _startedAt > 18 * 60)
            [self stopPlaybackWithMessage:@"No se ha recibido vídeo en el tiempo previsto." dismiss:NO];
    }
}
- (void)updateStreamStats:(CFTimeInterval)now {
    if (!_playback) return;
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:TVStatsKey];
    _statsLabel.hidden = !enabled || _lastFrameAt == 0 || _menuOpen;
    if (now - _statsAt < 2.0) return;
    const auto stats = _playback->stream.Stats();
    const auto decoded = _playback->video.DecodedFrames();
    const auto presented = _renderer ? _renderer->PresentedFrames() : 0;
    const auto generated = _renderer ? _renderer->InterpolatedPresentedFrames() : 0;
    const auto longGaps = _renderer ? _renderer->LongPresentationGaps() : 0;
    const auto buffer = _playback->video.PresentationStats();
    if (_statsAt > 0 && enabled) {
        const double seconds = now - _statsAt;
        const auto rate = [seconds](std::uint64_t current, std::uint64_t previous) {
            return current >= previous ? (current - previous) / seconds : 0.0;
        };
        const double mbps = rate(stats.received_bytes, _statsBytes) * 8.0 / 1000000.0;
        NSString *rtt = stats.transport_rtt_ms < 0 ? @"—" : [NSString stringWithFormat:@"%d ms",stats.transport_rtt_ms];
        using HW = lunaone::apple::VideoDecoder::HardwareStatus;
        const auto hardware = _playback->video.HardwareState();
        NSString *decoder = hardware == HW::Hardware ? @"HW" : hardware == HW::Software ? @"SW" : @"Sin confirmar";
        const auto dec = _playback->video.Stats();
        const auto work = _playback->decodeWorker.Stats();
        const CGSize target = _renderer ? ((CAMetalLayer *)_renderer->Layer()).drawableSize : CGSizeZero;
        NSString *smoothing = !_smoothingEnabled ? @"OFF" :
            (!_renderer || !_renderer->SupportsInterpolation()) ? @"No disponible" :
            _smoothingPolicy.Suspended(now) ? @"En pausa (carga)" : @"AUTO";
        _statsLabel.text = [NSString stringWithFormat:
            @"  RX %d×%d · %.1f Mb/s · RTT %@ · sol. %d FPS\n"
            @"  FPS: RX %.1f · DEC %.1f · Envío GPU %.1f · Pantalla %.1f\n"
            @"  Decoder %@ · Metal %.0f×%.0f · Ciclo UI %.1f Hz\n"
            @"  Envío Metal %.1f ms (pico %.1f ms) · GPU ocupada %.1f/s\n"
            @"  Suavizado %@ · FPS generados %.1f (incluidos en Pantalla)\n"
            @"  Búfer %lu/%lu · objetivo %lu · espera %.1f ms · vacíos %.1f/s · precarga %.1f/s\n"
            @"  Reemplazos/s: lleno %.1f · viejo %.1f · PTS %.1f · ráfaga máx %lu · pausa máx %.0f ms\n"
            @"  Intervalos de pantalla >25 ms: %.1f/s (referencia 60 FPS)\n"
            @"  Descartes red %llu · DEC %llu · Reemplazos %llu · Fallos %llu\n"
            @"  RTX %llu · NACK %llu · RX pausa %.0f ms · ráfaga %lu\n"
            @"  Cola DEC %lu/%lu · espera máx %.0f ms · envío máx %.0f ms · pérdidas %llu\n"
            @"  Reinicios DEC %llu · espera reset máx %.1f ms · pendientes máx %u · reloj saltos %llu  ",
            _videoWidth, _videoHeight, mbps, rtt, _requestedPrefs.fps,
            rate(stats.video_units, _statsReceived), rate(decoded, _statsDecoded),
            rate(_shownFrames, _statsFrames), rate(presented, _statsPresented),
            decoder, target.width, target.height, rate(_displayTicks, _statsTicks),
            _renderSamples ? _renderSubmitMs / _renderSamples : 0.0, _renderSubmitPeakMs,
            rate(_gpuBusyTicks, _statsGpuBusyTicks), smoothing, rate(generated, _statsInterpolated),
            (unsigned long)buffer.depth, (unsigned long)buffer.capacity, (unsigned long)buffer.target, buffer.last_wait_ms,
            rate(buffer.empty_polls, _statsEmptyPolls), rate(buffer.prime_waits, _statsPrimeWaits),
            rate(buffer.overflow, _statsOverflow), rate(buffer.expired, _statsExpired),
            rate(buffer.rejected_pts, _statsRejectedPTS), (unsigned long)buffer.peak_burst, buffer.peak_arrival_gap_ms,
            rate(longGaps, _statsLongGaps),
            (unsigned long long)stats.video_units_dropped, (unsigned long long)dec.dropped,
            (unsigned long long)buffer.replaced, (unsigned long long)dec.failures,
            (unsigned long long)stats.rtx_recovered, (unsigned long long)stats.nack_requested,
            work.peak_arrival_gap_ms, (unsigned long)work.peak_burst,
            (unsigned long)work.depth, (unsigned long)work.peak_depth,
            work.peak_wait_ms, work.peak_submit_ms, (unsigned long long)work.discarded,
            (unsigned long long)dec.restarts, dec.reset_peak_ms, dec.peak_pending,
            (unsigned long long)buffer.clock_drops];
    }
    _statsAt = now;
    _statsBytes = stats.received_bytes;
    _statsFrames = _shownFrames;
    _statsReceived = stats.video_units;
    _statsDecoded = decoded;
    _statsPresented = presented;
    _statsInterpolated = generated;
    _statsTicks = _displayTicks;
    _statsGpuBusyTicks = _gpuBusyTicks;
    _statsEmptyPolls = buffer.empty_polls;
    _statsPrimeWaits = buffer.prime_waits;
    _statsOverflow = buffer.overflow;
    _statsExpired = buffer.expired;
    _statsRejectedPTS = buffer.rejected_pts;
    _statsLongGaps = longGaps;
    _renderSubmitMs = 0.0;
    _renderSubmitPeakMs = 0.0;
    _renderSamples = 0;
}
- (void)closePlayer {
    [self stopPlaybackWithMessage:nil dismiss:YES];
}
- (void)enteredBackground:(NSNotification *)note {
    [self closePlayer];
}
- (void)audioInterrupted:(NSNotification *)note {
    if ([note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_playback && !self->_stopping)
                [self stopPlaybackWithMessage:@"El sistema ha interrumpido el audio." dismiss:NO];
        });
    }
}
- (void)stopPlaybackWithMessage:(NSString *)message dismiss:(BOOL)dismiss {
    _dismissOnStop = _dismissOnStop || dismiss;
    if (_stopping) return;
    if (!_playback && !_renderer && !_displayLink && !_audioActive && _started && dismiss) {
        UIViewController *presenter = self.presentingViewController;
        if (presenter.presentedViewController == self)
            [presenter dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    _stopping = YES;
    _frameHistory.Reset();
    _smoothingPolicy.Reset();
    _menuOpen = NO;
    _menuBackdrop.hidden = YES;
    _statsLabel.hidden = YES;
    [self setGamepadCapture:NO];
    if (_playback) {
        _playback->stream.SetGamepad(lunanx::input::GamepadState{});
        _playback->stream.SetControllerConnected(false);
    }
    [self detachGamepad];
    [_displayLink invalidate];
    _displayLink = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    _panel.hidden = NO;
    _playerStatus.text = @"Cerrando conexión…";
    _exitButton.enabled = NO;
    auto playback = std::make_shared<std::shared_ptr<TVPlayback>>(std::move(_playback));
    // La desconexión puede esperar a la red: nunca bloquear el hilo de tvOS.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if (*playback) {
                try { (*playback)->stream.Stop(true); } catch (...) {}
                playback->reset();
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_renderer) {
                    [self->_renderer->Layer() removeFromSuperlayer];
                    self->_renderer.reset();
                }
                if (self->_audioActive) {
                    [AVAudioSession.sharedInstance setActive:NO error:NULL];
                    self->_audioActive = NO;
                }
                if (self->_idleTimerChanged) {
                    UIApplication.sharedApplication.idleTimerDisabled = self->_previousIdleTimer;
                    self->_idleTimerChanged = NO;
                }
                self->_stopping = NO;
                self->_exitButton.enabled = YES;
                self->_playerStatus.text = message ?: @"Partida finalizada.";
                [self setNeedsFocusUpdate];
                if (self->_dismissOnStop) {
                    // Cerrar también cualquier diálogo de ajustes presentado por el jugador.
                    UIViewController *presenter = self.presentingViewController;
                    if (presenter.presentedViewController == self)
                        [presenter dismissViewControllerAnimated:YES completion:nil];
                } else if (self.presentedViewController) {
                    [self dismissViewControllerAnimated:YES completion:nil];
                }
            });
        }
    });
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed && (_playback || _displayLink))
        [self stopPlaybackWithMessage:nil dismiss:NO];
}
@end

@interface LunaGameCell : UICollectionViewCell
@property(nonatomic, strong) UIImageView *artwork;
@property(nonatomic, strong) UILabel *gameTitle;
@property(nonatomic, strong) UILabel *offer;
@property(nonatomic, copy) NSString *imageKey;
@property(nonatomic, strong) NSURLSessionDataTask *imageTask;
@end

@implementation LunaGameCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.contentView.backgroundColor = [UIColor colorWithRed:0.19 green:0.13 blue:0.29 alpha:1];
    self.contentView.layer.cornerRadius = 16;
    self.contentView.clipsToBounds = YES;
    self.artwork = [[UIImageView alloc] init];
    self.artwork.contentMode = UIViewContentModeScaleAspectFill;
    self.artwork.clipsToBounds = YES;
    self.artwork.backgroundColor = [UIColor colorWithRed:0.26 green:0.19 blue:0.40 alpha:1];
    self.gameTitle = CatalogLabel(@"", 27, YES);
    self.gameTitle.numberOfLines = 2;
    self.offer = CatalogLabel(@"", 20, NO);
    self.offer.numberOfLines = 1;
    self.offer.textColor = [UIColor colorWithRed:0.78 green:0.69 blue:1 alpha:1];
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[self.gameTitle,self.offer]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 4;
    self.artwork.translatesAutoresizingMaskIntoConstraints = NO;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:self.artwork];
    [self.contentView addSubview:labels];
    [NSLayoutConstraint activateConstraints:@[
        [self.artwork.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
        [self.artwork.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
        [self.artwork.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
        [self.artwork.heightAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.5625],
        [labels.topAnchor constraintEqualToAnchor:self.artwork.bottomAnchor constant:10],
        [labels.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
        [labels.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
        [labels.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-8]
    ]];
    return self;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    [self.imageTask cancel];
    self.imageTask = nil;
    self.imageKey = nil;
    self.artwork.image = nil;
    self.gameTitle.text = @"";
    self.offer.text = @"";
}
- (BOOL)canBecomeFocused { return YES; }
- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)context
      withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {
    [super didUpdateFocusInContext:context withAnimationCoordinator:coordinator];
    BOOL focused = context.nextFocusedView == self;
    [coordinator addCoordinatedAnimations:^{
        self.transform = focused ? CGAffineTransformMakeScale(1.05,1.05) : CGAffineTransformIdentity;
        self.contentView.layer.borderWidth = focused ? 4 : 0;
        self.contentView.layer.borderColor = UIColor.whiteColor.CGColor;
    } completion:nil];
}
@end

@interface LunaShelfHeader : UICollectionReusableView
@property(nonatomic,strong) UILabel *heading;
@end
@implementation LunaShelfHeader
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.heading = CatalogLabel(@"",36,YES);
    self.heading.numberOfLines = 1;
    self.heading.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.heading];
    [NSLayoutConstraint activateConstraints:@[
        [self.heading.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
        [self.heading.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
        [self.heading.centerYAnchor constraintEqualToAnchor:self.centerYAnchor]
    ]];
    return self;
}
@end

@interface LunaCatalogController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UITextFieldDelegate>
- (instancetype)initWithRegistration:(const DeviceRegistration &)registration;
@property(nonatomic,strong) UICollectionView *collection;
@property(nonatomic,strong) UILabel *status;
@property(nonatomic,strong) UIButton *reloadButton;
@property(nonatomic,strong) UIButton *backButton;
@property(nonatomic,strong) UIButton *clearSearchButton;
@property(nonatomic,strong) UITextField *searchField;
@property(nonatomic,copy) NSString *planLabel;
- (void)applySearch;
- (void)updateCatalogStatus;
- (void)updateCatalogControls;
@property(nonatomic,strong) NSCache<NSString *,UIImage *> *imageCache;
@property(nonatomic,strong) NSURLSession *artSession;
@end

@implementation LunaCatalogController {
    DeviceRegistration _catalogRegistration;
    std::shared_ptr<LunaClient> _client;
    std::vector<Shelf> _allShelves;
    std::vector<Shelf> _shelves;
    BOOL _loading;
    BOOL _detailLoading;
    BOOL _closed;
}
- (instancetype)initWithRegistration:(const DeviceRegistration &)registration {
    self = [super initWithNibName:nil bundle:nil];
    if (self) _catalogRegistration = registration;
    return self;
}
- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.title = title;
    button.configuration = config;
    [button addTarget:self action:action forControlEvents:UIControlEventPrimaryActionTriggered];
    return button;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:0.09 green:0.06 blue:0.16 alpha:1];
    self.imageCache = [[NSCache alloc] init];
    self.imageCache.totalCostLimit = 32 * 1024 * 1024;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.HTTPShouldSetCookies = NO;
    config.HTTPCookieStorage = nil;
    config.timeoutIntervalForRequest = 20;
    config.HTTPMaximumConnectionsPerHost = 4;
    self.artSession = [NSURLSession sessionWithConfiguration:config];

    UILabel *title = CatalogLabel(@"LunaTV  ·  Biblioteca",52,YES);
    self.backButton = [self button:@"Volver" action:@selector(closeCatalog)];
    self.reloadButton = [self button:@"Actualizar" action:@selector(loadCatalog)];
    UIButton *settingsButton = [self button:@"Ajustes" action:@selector(openCatalogSettings)];
    UIStackView *bar = [[UIStackView alloc] initWithArrangedSubviews:@[title,settingsButton,self.reloadButton,self.backButton]];
    bar.axis = UILayoutConstraintAxisHorizontal;
    bar.alignment = UIStackViewAlignmentCenter;
    bar.spacing = 30;
    [title setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    self.searchField = [[UITextField alloc] init];
    self.searchField.placeholder = @"Buscar videojuegos por título";
    self.searchField.font = [UIFont systemFontOfSize:32];
    self.searchField.borderStyle = UITextBorderStyleRoundedRect;
    self.searchField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchField.returnKeyType = UIReturnKeySearch;
    self.searchField.delegate = self;
    [self.searchField addTarget:self action:@selector(searchChanged:) forControlEvents:UIControlEventEditingChanged];
    self.clearSearchButton = [self button:@"Borrar búsqueda" action:@selector(clearSearch)];
    UIStackView *searchBar = [[UIStackView alloc] initWithArrangedSubviews:@[self.searchField,self.clearSearchButton]];
    searchBar.axis = UILayoutConstraintAxisHorizontal;
    searchBar.alignment = UIStackViewAlignmentCenter;
    searchBar.spacing = 28;
    self.status = CatalogLabel(@"Conectando con Amazon Luna…",27,NO);
    self.status.textColor = UIColor.lightGrayColor;
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.scrollDirection = UICollectionViewScrollDirectionVertical;
    layout.minimumInteritemSpacing = 36;
    layout.minimumLineSpacing = 40;
    layout.sectionInset = UIEdgeInsetsMake(10,12,30,12);
    layout.headerReferenceSize = CGSizeMake(1,70);
    self.collection = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.collection.backgroundColor = UIColor.clearColor;
    self.collection.dataSource = self;
    self.collection.delegate = self;
    self.collection.remembersLastFocusedIndexPath = YES;
    [self.collection registerClass:LunaGameCell.class forCellWithReuseIdentifier:@"game"];
    [self.collection registerClass:LunaShelfHeader.class forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"shelf"];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[bar,searchBar,self.status,self.collection]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 20;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:40],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-40],
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10],
        [self.backButton.widthAnchor constraintEqualToConstant:210],
        [self.reloadButton.widthAnchor constraintEqualToConstant:250],
        [self.searchField.heightAnchor constraintEqualToConstant:76],
        [self.clearSearchButton.widthAnchor constraintEqualToConstant:300]
    ]];
    [self loadCatalog];
}
- (void)openCatalogSettings { TVShowSettings(self); }
- (NSString *)searchQuery {
    return [(self.searchField.text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
- (void)updateCatalogControls {
    BOOL ready = !_loading && !_detailLoading && !_closed;
    self.reloadButton.enabled = ready;
    self.searchField.enabled = ready && _client != nullptr;
    self.clearSearchButton.enabled = self.searchField.enabled && [self searchQuery].length > 0;
}
- (void)updateCatalogStatus {
    NSUInteger count = 0;
    for (const auto &s : _shelves) count += s.games.size();
    NSString *query = [self searchQuery];
    self.status.textColor = UIColor.lightGrayColor;
    if (query.length) {
        self.status.text = count ? [NSString stringWithFormat:@"%lu fichas coinciden con la búsqueda", (unsigned long)count] : @"No se encontraron juegos. Prueba otro título.";
    } else {
        self.status.text = count ? [NSString stringWithFormat:@"%lu fichas mostradas%@", (unsigned long)count, self.planLabel.length ? [@" · " stringByAppendingString:self.planLabel] : @""] : @"Amazon no ha devuelto juegos en la biblioteca.";
    }
}
- (void)applySearch {
    if (_closed || _loading || _detailLoading || !_client) return;
    NSString *query = [self searchQuery];
    _shelves = _allShelves;
    if (query.length) {
        for (auto &shelf : _shelves) {
            auto &games = shelf.games;
            games.erase(std::remove_if(games.begin(), games.end(),
                [query](const Game &game) {
                    return [Text(game.title) rangeOfString:query options:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)].location == NSNotFound;
                }), games.end());
        }
        _shelves.erase(std::remove_if(_shelves.begin(), _shelves.end(),
            [](const Shelf &s){ return s.games.empty(); }), _shelves.end());
    }
    [self.collection reloadData];
    [self.collection setContentOffset:CGPointZero animated:NO];
    [self updateCatalogStatus];
    [self updateCatalogControls];
    [self setNeedsFocusUpdate];
}
- (void)searchChanged:(UITextField *)field { [self applySearch]; }
- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self applySearch];
    return YES;
}
- (void)textFieldDidEndEditing:(UITextField *)textField { [self applySearch]; }
- (void)clearSearch {
    self.searchField.text = @"";
    [self applySearch];
}
- (void)closeCatalog {
    _closed = YES;
    [self.artSession invalidateAndCancel];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed) {
        _closed = YES;
        [self.artSession invalidateAndCancel];
    }
}
- (void)loadCatalog {
    if (_loading || _detailLoading || _closed) return;
    _loading = YES;
    [self updateCatalogControls];
    self.status.textColor = UIColor.lightGrayColor;
    self.status.text = @"Conectando con Amazon Luna…";
    auto registration = std::make_shared<DeviceRegistration>(_catalogRegistration);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool {
            NSString *failure = nil;
            auto client = std::shared_ptr<LunaClient>();
            auto shelves = std::make_shared<std::vector<Shelf>>();
            try {
                PrepareTVStorage();
                CookieJar jar;
                jar.SetCookies(registration->cookies);
                client = std::make_shared<LunaClient>(std::move(jar), *registration);
                client->SignIn();
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!self->_closed) self.status.text = @"Descargando biblioteca…";
                });
                *shelves = client->FetchShelves();
                shelves->erase(std::remove_if(shelves->begin(), shelves->end(),
                    [](const Shelf &s){ return s.games.empty(); }), shelves->end());
            } catch (const SignInRequired &) {
                failure = @"Amazon requiere una nueva vinculación. Vuelve y cierra la sesión.";
            } catch (const std::exception &) {
                failure = @"No se pudo cargar el catálogo de Luna. Comprueba la red y pulsa Actualizar.";
            } catch (...) {
                failure = @"Error inesperado al cargar el catálogo.";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_closed) return;
                self->_loading = NO;
                if (failure) {
                    [self updateCatalogControls];
                    self.status.text = failure;
                    self.status.textColor = UIColor.systemOrangeColor;
                    return;
                }
                self->_client = client;
                self->_allShelves = std::move(*shelves);
                self.planLabel = Text(client->PlanLabel());
                [self applySearch];
            });
        }
    });
}
- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)collectionView {
    return (NSInteger)_shelves.size();
}
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_shelves[(size_t)section].games.size();
}
- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat width = MAX(200, std::floor((CGRectGetWidth(collectionView.bounds)-24-3*36)/4));
    return CGSizeMake(width, std::floor(width*0.5625)+110);
}
- (__kindof UICollectionReusableView *)collectionView:(UICollectionView *)collectionView viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)indexPath {
    LunaShelfHeader *header = [collectionView dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"shelf" forIndexPath:indexPath];
    header.heading.text = Text(_shelves[(size_t)indexPath.section].title);
    return header;
}
- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    LunaGameCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"game" forIndexPath:indexPath];
    const Game &game = _shelves[(size_t)indexPath.section].games[(size_t)indexPath.item];
    cell.gameTitle.text = Text(game.title);
    cell.offer.text = Text(game.offer_tag);
    [cell.imageTask cancel];
    cell.imageTask = nil;
    cell.artwork.image = nil;
    NSString *key = Text(game.image_landscape.empty() ? game.image_portrait : game.image_landscape);
    cell.imageKey = key;
    UIImage *cached = [self.imageCache objectForKey:key];
    if (cached) { cell.artwork.image = cached; return cell; }
    NSURL *url = [NSURL URLWithString:key];
    if (!url || ![url.scheme.lowercaseString isEqualToString:@"https"]) return cell;
    __weak LunaGameCell *weakCell = cell;
    NSCache *cache = self.imageCache;
    cell.imageTask = [self.artSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data.length || data.length > 10*1024*1024) return;
        if ([response isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)response).statusCode != 200) return;
        UIImage *image = [UIImage imageWithData:data];
        if (!image) return;
        NSUInteger cost = (NSUInteger)(image.size.width*image.scale*image.size.height*image.scale*4);
        [cache setObject:image forKey:key cost:cost];
        dispatch_async(dispatch_get_main_queue(), ^{
            LunaGameCell *target = weakCell;
            if ([target.imageKey isEqualToString:key]) target.artwork.image = image;
        });
    }];
    [cell.imageTask resume];
    return cell;
}
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (_loading || _detailLoading || !_client || _closed) return;
    _detailLoading = YES;
    [self updateCatalogControls];
    auto game = std::make_shared<Game>(_shelves[(size_t)indexPath.section].games[(size_t)indexPath.item]);
    auto client = _client;
    self.status.text = @"Cargando ficha del juego…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        BOOL complete = YES;
        try { *game = client->FetchGameDetail(*game); }
        catch (...) { complete = NO; }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_closed) return;
            self->_detailLoading = NO;
            [self updateCatalogControls];
            [self updateCatalogStatus];
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            if (!complete) [parts addObject:@"No se pudo descargar la ficha completa."];
            if (!game->description.empty()) [parts addObject:Text(game->description)];
            if (!game->publisher.empty()) [parts addObject:[@"Distribuidor: " stringByAppendingString:Text(game->publisher)]];
            if (!game->age_rating.empty()) [parts addObject:[@"Edad: " stringByAppendingString:Text(game->age_rating)]];
            if (!game->offer_tag.empty()) [parts addObject:Text(game->offer_tag)];
            if (game->play_token.empty() || game->game_id.empty())
                [parts addObject:@"Amazon no ha confirmado el permiso para jugar a este título."];
            NSString *message = [parts componentsJoinedByString:@"\n\n"];
            if (message.length > 850) message = [[message substringToIndex:850] stringByAppendingString:@"…"];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:Text(game->title) message:message preferredStyle:UIAlertControllerStyleAlert];
            if (complete && !game->play_token.empty() && !game->game_id.empty()) {
                [alert addAction:[UIAlertAction actionWithTitle:@"Jugar" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    // Esperar a que el diálogo termine de cerrarse antes de presentar el jugador.
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self->_closed) return;
                        LunaTVPlayerController *player = [[LunaTVPlayerController alloc] initWithClient:client game:*game];
                        if (self.presentedViewController) {
                            [self dismissViewControllerAnimated:YES completion:^{
                                if (!self->_closed) [self presentViewController:player animated:YES completion:nil];
                            }];
                        } else {
                            [self presentViewController:player animated:YES completion:nil];
                        }
                    });
                }]];
            }
            [alert addAction:[UIAlertAction actionWithTitle:@"Volver" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}
@end

@interface LunaTVController : GCEventViewController

@property(nonatomic, strong) UIButton *loginButton;
@property(nonatomic, strong) UIButton *logoutButton;
@property(nonatomic, strong) UILabel *headline;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UILabel *codeLabel;
@property(nonatomic, strong) UILabel *urlLabel;
@property(nonatomic, strong) UIImageView *qrView;
@property(nonatomic, strong) UIImageView *logo;

@end

@implementation LunaTVController {
    std::shared_ptr<std::atomic_bool> _cancelled;
    DeviceRegistration _registration;
    BOOL _signingIn;
    BOOL _signedIn;
    BOOL _restoring;
    BOOL _hasSavedSession;
}

- (UILabel *)label:(NSString *)text
              size:(CGFloat)size
              bold:(BOOL)bold
             color:(UIColor *)color {

    UILabel *label = [[UILabel alloc] init];

    label.text = text;
    label.textColor = color;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;

    label.font = bold
        ? [UIFont boldSystemFontOfSize:size]
        : [UIFont systemFontOfSize:size];

    return label;
}

- (void)setButtonTitle:(NSString *)title {

    UIButtonConfiguration *config =
        [UIButtonConfiguration filledButtonConfiguration];

    config.title = title;
    config.cornerStyle =
        UIButtonConfigurationCornerStyleLarge;

    self.loginButton.configuration = config;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.overrideUserInterfaceStyle =
        UIUserInterfaceStyleDark;

    self.view.backgroundColor =
        [UIColor colorWithRed:0.09
                        green:0.06
                         blue:0.16
                        alpha:1.0];

    UIColor *purple =
        [UIColor colorWithRed:0.74
                        green:0.63
                         blue:1.0
                        alpha:1.0];

    // Logo

    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration
            configurationWithPointSize:90
            weight:UIImageSymbolWeightMedium];

    self.logo = [[UIImageView alloc]
        initWithImage:[UIImage
            systemImageNamed:@"moon.fill"
            withConfiguration:symbolConfig]];

    self.logo.tintColor = purple;
    self.logo.contentMode =
        UIViewContentModeScaleAspectFit;

    // Titulo

    UILabel *title =
        [self label:@"LunaTV"
               size:76
               bold:YES
              color:UIColor.whiteColor];

    self.headline =
        [self label:@"Tu próxima partida empieza aquí"
               size:42
               bold:YES
              color:UIColor.whiteColor];

    self.statusLabel =
        [self label:@"Disfruta de Amazon Luna en tu Apple TV"
               size:30
               bold:NO
              color:UIColor.lightGrayColor];

    // Codigo QR

    self.qrView = [[UIImageView alloc] init];
    self.qrView.contentMode =
        UIViewContentModeScaleAspectFit;

    self.qrView.layer.magnificationFilter =
        kCAFilterNearest;

    self.qrView.hidden = YES;

    // Codigo de Amazon

    self.codeLabel =
        [self label:@""
               size:54
               bold:YES
              color:UIColor.whiteColor];

    self.codeLabel.hidden = YES;

    self.urlLabel =
        [self label:@""
               size:27
               bold:NO
              color:purple];

    self.urlLabel.hidden = YES;

    // Boton principal

    self.loginButton =
        [UIButton buttonWithType:UIButtonTypeSystem];

    [self setButtonTitle:@"Iniciar sesión con Amazon"];

    [self.loginButton
        addTarget:self
           action:@selector(loginPressed)
 forControlEvents:UIControlEventPrimaryActionTriggered];

    self.logoutButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *logoutConfig = [UIButtonConfiguration tintedButtonConfiguration];
    logoutConfig.title = @"Cerrar sesión";
    self.logoutButton.configuration = logoutConfig;
    [self.logoutButton addTarget:self action:@selector(confirmLogout)
        forControlEvents:UIControlEventPrimaryActionTriggered];
    self.logoutButton.hidden = YES;

    // Region

    const auto &market = FindAmazonMarket("es");

    UILabel *country =
        [self label:
            [NSString stringWithFormat:
                @"Región: %@", Text(market.native_name)]
               size:26
               bold:NO
              color:purple];

    // Organizacion de la pantalla

    UIStackView *stack = [[UIStackView alloc]
        initWithArrangedSubviews:@[
            self.logo,
            title,
            self.headline,
            self.statusLabel,
            self.qrView,
            self.codeLabel,
            self.urlLabel,
            self.loginButton,
            self.logoutButton,
            country
        ]];

    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 18;

    stack.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:stack];

    UILabel *footer =
        [self label:@"LunaTV v1.0 · Cliente no oficial"
               size:24
               bold:NO
              color:UIColor.lightGrayColor];

    footer.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:footer];

    NSLayoutConstraint *logoHeight =
        [self.logo.heightAnchor
            constraintEqualToConstant:100];

    logoHeight.priority = 999;

    NSLayoutConstraint *qrHeight =
        [self.qrView.heightAnchor
            constraintEqualToConstant:280];

    qrHeight.priority = 999;

    [NSLayoutConstraint activateConstraints:@[

        [stack.centerXAnchor
            constraintEqualToAnchor:
                self.view.centerXAnchor],

        [stack.centerYAnchor
            constraintEqualToAnchor:
                self.view.centerYAnchor],

        [stack.widthAnchor
            constraintLessThanOrEqualToConstant:1500],

        [self.logo.widthAnchor
            constraintEqualToConstant:100],

        logoHeight,

        [self.qrView.widthAnchor
            constraintEqualToConstant:280],

        qrHeight,

        [self.loginButton.widthAnchor
            constraintEqualToConstant:650],

        [self.loginButton.heightAnchor
            constraintEqualToConstant:90],

        [footer.centerXAnchor
            constraintEqualToAnchor:
                self.view.centerXAnchor],

        [footer.bottomAnchor
            constraintEqualToAnchor:
                self.view.safeAreaLayoutGuide.bottomAnchor
            constant:-10]
    ]];

    [self restoreSession];
}

// Enfoque automatico con el mando

- (NSArray<id<UIFocusEnvironment>> *)
    preferredFocusEnvironments {

    if (self.loginButton) {
        return @[self.loginButton];
    }

    return [super preferredFocusEnvironments];
}

// Ocultar los datos temporales del QR

- (void)hideChallenge {

    self.qrView.hidden = YES;
    self.qrView.image = nil;

    self.codeLabel.hidden = YES;
    self.codeLabel.text = @"";

    self.urlLabel.hidden = YES;
    self.urlLabel.text = @"";

    self.logo.hidden = NO;
}

// Actualizaciones de interfaz y estado: siempre en el hilo principal.
- (void)showSignedIn:(const DeviceRegistration &)registration
             message:(NSString *)message
               color:(UIColor *)color {
    _registration = registration;
    _signedIn = YES;
    NSString *name = Text(registration.customer_name);
    self.headline.text = name.length
        ? [NSString stringWithFormat:@"¡Bienvenido, %@!", name]
        : @"¡Bienvenido a LunaTV!";
    self.statusLabel.text = message;
    self.statusLabel.textColor = color;
    [self setButtonTitle:@"Abrir catálogo"];
    self.logoutButton.hidden = NO;
    self.loginButton.enabled = YES;
    [self setNeedsFocusUpdate];
}

- (void)showWelcome {
    _signedIn = NO;
    _registration = DeviceRegistration{};
    self.logoutButton.hidden = YES;
    [self hideChallenge];
    self.headline.text = @"Tu próxima partida empieza aquí";
    self.statusLabel.text = @"Disfruta de Amazon Luna en tu Apple TV";
    self.statusLabel.textColor = UIColor.lightGrayColor;
    [self setButtonTitle:@"Iniciar sesión con Amazon"];
    self.loginButton.enabled = YES;
    [self setNeedsFocusUpdate];
}

- (void)restoreFailed:(NSString *)message {
    _restoring = NO;
    _hasSavedSession = YES;
    self.headline.text = @"No se pudo recuperar la sesión";
    self.statusLabel.text = message;
    self.statusLabel.textColor = UIColor.systemOrangeColor;
    [self setButtonTitle:@"Opciones de sesión"];
    self.loginButton.enabled = YES;
    [self setNeedsFocusUpdate];
}

- (void)restoreSession {
    if (_restoring || _signingIn || _signedIn) return;
    _restoring = YES;
    self.headline.text = @"Recuperando sesión";
    self.statusLabel.text = @"Comprobando la sesión guardada...";
    self.statusLabel.textColor = UIColor.lightGrayColor;
    [self setButtonTitle:@"Conectando..."];
    self.loginButton.enabled = NO;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        auto registration = std::make_shared<DeviceRegistration>();
        OSStatus status = LoadSession(*registration);
        if (status == errSecItemNotFound) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_restoring = NO;
                self->_hasSavedSession = NO;
                [self showWelcome];
            });
            return;
        }
        if (status == errSecMissingEntitlement) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_restoring = NO;
                self->_hasSavedSession = NO;
                [self showWelcome];
                self.statusLabel.text = @"La firma no permite acceder al llavero. Puedes iniciar sesión sin guardarla.";
                self.statusLabel.textColor = UIColor.systemOrangeColor;
            });
            return;
        }
        if (status != errSecSuccess) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self restoreFailed:[NSString stringWithFormat:
                    @"No se pudo leer el llavero (OSStatus %d).", (int)status]];
            });
            return;
        }
        try {
            PrepareTVStorage();
            registration->cookies = AmazonAuth::RefreshCookies(*registration);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_restoring = NO;
                self->_hasSavedSession = YES;
                [self showSignedIn:*registration
                    message:@"Sesión de Amazon recuperada automáticamente"
                    color:UIColor.systemGreenColor];
            });
        } catch (const SignInRequired &) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self restoreFailed:@"Amazon solicita volver a vincular la cuenta. Puedes olvidar la sesión."];
            });
        } catch (const std::exception &) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self restoreFailed:@"No se pudo renovar la sesión. Puedes reintentar sin perderla."];
            });
        }
    });
}

// Cierre local: no revoca el dispositivo en los servidores de Amazon.
- (void)forgetSession {
    OSStatus status = DeleteSession();
    if (status != errSecSuccess && _hasSavedSession) {
        self.statusLabel.text = [NSString stringWithFormat:
            @"No se pudo borrar el llavero (OSStatus %d).", (int)status];
        self.statusLabel.textColor = UIColor.systemRedColor;
        return;
    }
    _hasSavedSession = NO;
    [self showWelcome];
}

- (void)confirmLogout {
    if (!_signedIn) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cerrar sesión"
        message:@"Se eliminará la sesión guardada en este Apple TV."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cerrar sesión" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) { [self forgetSession]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showSessionOptions {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Sesión de Amazon"
        message:@"Puedes reintentar o eliminar la sesión guardada de este Apple TV."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reintentar"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self restoreSession];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Olvidar sesión local"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [self forgetSession];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancelar"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Inicio de sesion real

- (void)loginPressed {

    if (_restoring) return;

    if (_signedIn) {
        if (!self.presentedViewController) {
            LunaCatalogController *catalog = [[LunaCatalogController alloc] initWithRegistration:_registration];
            catalog.modalPresentationStyle = UIModalPresentationFullScreen;
            [self presentViewController:catalog animated:YES completion:nil];
        }
        return;
    }

    if (_hasSavedSession) {
        [self showSessionOptions];
        return;
    }

    if (_signingIn) {

        if (_cancelled) {
            _cancelled->store(true);
        }

        self.statusLabel.text =
            @"Cancelando inicio de sesión...";

        self.loginButton.enabled = NO;
        return;
    }

    _signingIn = YES;

    _cancelled =
        std::make_shared<std::atomic_bool>(false);

    auto cancelled = _cancelled;

    self.headline.text =
        @"Conectando con Amazon";

    self.statusLabel.text =
        @"Solicitando código de vinculación...";

    self.statusLabel.textColor =
        UIColor.lightGrayColor;

    [self setButtonTitle:@"Cancelar"];

    // Ejecutar la conexion fuera del hilo de interfaz

    dispatch_async(
        dispatch_get_global_queue(
            QOS_CLASS_USER_INITIATED, 0), ^{


        try {

            PrepareTVStorage();

            // Iniciar autenticacion con Amazon

            auto result = AmazonAuth::SignInWithCode(
                "es",

                [self, cancelled](
                    const DeviceCodeChallenge &challenge) {

                    NSString *code =
                        Text(challenge.user_code);

                    NSString *url =
                        Text(challenge.verification_url);

                    const std::string address =
                        challenge.verification_url;

                    dispatch_async(
                        dispatch_get_main_queue(), ^{

                        if (cancelled->load()) {
                            return;
                        }

                        self.logo.hidden = YES;

                        self.headline.text =
                            @"Vincula tu cuenta de Amazon";

                        self.statusLabel.text =
                            @"Escanea el QR con tu móvil "
                             "e introduce el código";

                        self.codeLabel.text = code;
                        self.codeLabel.hidden = NO;

                        self.urlLabel.text = url;
                        self.urlLabel.hidden = NO;

                        self.qrView.image =
                            CreateQR(address);

                        self.qrView.hidden =
                            self.qrView.image == nil;
                    });
                },

                [cancelled]() {
                    return cancelled->load();
                }
            );

            auto registration =
                std::make_shared<DeviceRegistration>(
                    std::move(result));

            dispatch_async(
                dispatch_get_main_queue(), ^{

                self->_signingIn = NO;

                [self hideChallenge];

                if (cancelled->load()) {

                    self.headline.text =
                        @"Inicio de sesión cancelado";

                    self.statusLabel.text =
                        @"Puedes volver a intentarlo.";

                    self.loginButton.enabled = YES;

                    [self setButtonTitle:
                        @"Iniciar sesión con Amazon"];

                    return;
                }

                OSStatus status = SaveSession(*registration);
                self->_hasSavedSession = (status == errSecSuccess);
                NSString *message = self->_hasSavedSession
                    ? @"Cuenta vinculada y sesión guardada de forma segura"
                    : [NSString stringWithFormat:
                        @"Cuenta vinculada, pero no se pudo guardar la sesión (OSStatus %d).", (int)status];
                [self showSignedIn:*registration message:message
                    color:self->_hasSavedSession ? UIColor.systemGreenColor : UIColor.systemOrangeColor];
            });


        } catch (const std::exception &error) {

            // No mostrar cuerpos de respuesta o credenciales de Amazon en pantalla.
            NSString *errorDetail = @"No se pudo completar la vinculación. Comprueba la conexión e inténtalo de nuevo.";
            const std::string detail = error.what();
            if (detail == "No se encuentra la carpeta Cache de tvOS" ||
                detail == "No se pudo configurar el almacenamiento tvOS") {
                errorDetail = Text(detail);
            }

            if (errorDetail.length == 0) {
                errorDetail = @"Error desconocido";
            }

            dispatch_async(
                dispatch_get_main_queue(), ^{

                self->_signingIn = NO;

                [self hideChallenge];

                if (cancelled->load()) {

                    self.headline.text =
                        @"Inicio de sesión cancelado";

                    self.statusLabel.text =
                        @"Puedes volver a intentarlo.";

                    self.statusLabel.textColor =
                        UIColor.lightGrayColor;

                } else {

                    self.headline.text =
                        @"Error de autenticación";

                    self.statusLabel.text =
                        errorDetail;

                    self.statusLabel.textColor =
                        UIColor.systemRedColor;
                }

                self.loginButton.enabled = YES;

                [self setButtonTitle:
                    @"Iniciar sesión con Amazon"];
            });
        }
    });
}

@end

// Inicio de la aplicacion

@interface LunaTVAppDelegate :
    UIResponder <UIApplicationDelegate>

@property(nonatomic, strong) UIWindow *window;

@end

@implementation LunaTVAppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:
        (NSDictionary *)launchOptions {

    self.window = [[UIWindow alloc]
        initWithFrame:UIScreen.mainScreen.bounds];

    LunaTVController *root = [[LunaTVController alloc] init];
    root.controllerUserInteractionEnabled = YES;
    self.window.rootViewController = root;

    [self.window makeKeyAndVisible];

    return YES;
}

@end

int main(int argc, char *argv[]) {

    @autoreleasepool {

        return UIApplicationMain(
            argc,
            argv,
            nil,
            NSStringFromClass(
                LunaTVAppDelegate.class));
    }
}
