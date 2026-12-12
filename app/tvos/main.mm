
#import <UIKit/UIKit.h>

#include "luna/amazon_auth.hpp"
#include "ui/device_qr.hpp"

#include <atomic>
#include <memory>
#include <exception>
#include <cstdlib>
#include <stdexcept>
#include "core/app_paths.hpp"

using namespace lunanx::luna;

// Convertir texto C++ a NSString

static NSString *Text(const std::string &value) {
    return [NSString stringWithUTF8String:
        value.c_str()] ?: @"";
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

@interface LunaTVController : UIViewController

@property(nonatomic, strong) UIButton *loginButton;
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
            country
        ]];

    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 18;

    stack.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:stack];

    UILabel *footer =
        [self label:@"LunaTV v0.2 · Cliente no oficial"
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

// Inicio de sesion real

- (void)loginPressed {

    if (_signedIn) {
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

            // Configurar almacenamiento compatible con tvOS

            NSURL *cache = [
                NSFileManager.defaultManager
                URLsForDirectory:NSCachesDirectory
                inDomains:NSUserDomainMask
            ].firstObject;

            if (!cache) {
                throw std::runtime_error(
                    "No se encuentra la carpeta Cache de tvOS"
                );
            }

            NSURL *dataPath = [
                cache URLByAppendingPathComponent:@"LunaTV"
                isDirectory:YES
            ];

            if (!dataPath.fileSystemRepresentation ||
                setenv("LUNAONE_DATA_DIR",
                       dataPath.fileSystemRepresentation,
                       1) != 0) {

                throw std::runtime_error(
                    "No se pudo configurar el almacenamiento tvOS"
                );
            }

            // Crear la carpeta con los permisos necesarios

            lunanx::PrepareAppStorage();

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

                // Conservar la sesion en memoria

                self->_registration = *registration;
                self->_signedIn = YES;

                NSString *name =
                    Text(registration->customer_name);

                self.headline.text =
                    name.length > 0
                    ? [NSString stringWithFormat:
                        @"¡Bienvenido, %@!", name]
                    : @"¡Bienvenido a LunaTV!";

                self.statusLabel.text =
                    @"Cuenta de Amazon vinculada correctamente";

                self.statusLabel.textColor =
                    UIColor.systemGreenColor;

                [self setButtonTitle:@"Sesión iniciada"];

                self.loginButton.enabled = NO;
            });


        } catch (const std::exception &error) {

            NSString *errorDetail =
                [NSString stringWithUTF8String:error.what()];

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

    self.window.rootViewController =
        [[LunaTVController alloc] init];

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
