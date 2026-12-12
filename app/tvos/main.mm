
#import <UIKit/UIKit.h>
#include "luna/amazon_auth.hpp"

@interface LunaTVController : UIViewController

@property(nonatomic, strong) UIButton *loginButton;

@end

@implementation LunaTVController

- (UILabel *)createLabel:(NSString *)text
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

    // Logo de LunaTV

    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration
            configurationWithPointSize:110
            weight:UIImageSymbolWeightMedium];

    UIImageView *logo = [[UIImageView alloc]
        initWithImage:[UIImage
            systemImageNamed:@"moon.fill"
            withConfiguration:symbolConfig]];

    logo.tintColor = purple;
    logo.contentMode = UIViewContentModeScaleAspectFit;

    // Titulo principal

    UILabel *title =
        [self createLabel:@"LunaTV"
                     size:100
                     bold:YES
                    color:UIColor.whiteColor];

    UILabel *headline =
        [self createLabel:
            @"Tu próxima partida empieza aquí"
                     size:48
                     bold:YES
                    color:UIColor.whiteColor];

    UILabel *subtitle =
        [self createLabel:
            @"Disfruta de Amazon Luna en tu Apple TV"
                     size:32
                     bold:NO
                    color:UIColor.lightGrayColor];

    // Boton de inicio de sesion

    self.loginButton =
        [UIButton buttonWithType:UIButtonTypeSystem];

    UIButtonConfiguration *config =
        [UIButtonConfiguration filledButtonConfiguration];

    config.title = @"Iniciar sesión con Amazon";
    config.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    self.loginButton.configuration = config;

    [self.loginButton
        addTarget:self
           action:@selector(loginPressed)
 forControlEvents:UIControlEventPrimaryActionTriggered];

    // Region de Amazon Luna

    const auto &market =
        lunanx::luna::FindAmazonMarket("es");

    NSString *region =
        [NSString stringWithUTF8String:
            market.native_name.c_str()];

    UILabel *country =
        [self createLabel:
            [NSString stringWithFormat:
                @"Región: %@", region]
                     size:28
                     bold:NO
                    color:purple];

    // Organizacion de la pantalla

    UIStackView *stack = [[UIStackView alloc]
        initWithArrangedSubviews:@[
            logo,
            title,
            headline,
            subtitle,
            self.loginButton,
            country
        ]];

    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 26;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    [stack setCustomSpacing:50 afterView:subtitle];

    [self.view addSubview:stack];

    // Pie de pantalla

    UILabel *footer =
        [self createLabel:
            @"LunaTV v0.2 · Cliente no oficial"
                     size:24
                     bold:NO
                    color:UIColor.lightGrayColor];

    footer.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:footer];

    [NSLayoutConstraint activateConstraints:@[

        [stack.centerXAnchor
            constraintEqualToAnchor:
                self.view.centerXAnchor],

        [stack.centerYAnchor
            constraintEqualToAnchor:
                self.view.centerYAnchor],

        [stack.widthAnchor
            constraintLessThanOrEqualToAnchor:
                self.view.safeAreaLayoutGuide.widthAnchor
            constant:-100],

        [logo.heightAnchor
            constraintEqualToConstant:120],

        [logo.widthAnchor
            constraintEqualToConstant:120],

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
            constant:-20]
    ]];
}

// Seleccionar automaticamente el boton con el mando

- (NSArray<id<UIFocusEnvironment>> *)
    preferredFocusEnvironments {

    if (self.loginButton) {
        return @[self.loginButton];
    }

    return [super preferredFocusEnvironments];
}

// Prueba del boton de inicio de sesion

- (void)loginPressed {

    UIAlertController *alert =
        [UIAlertController
            alertControllerWithTitle:@"Amazon Luna"
            message:@"El botón funciona. El inicio de sesión mediante QR se incorporará en la siguiente actualización."
            preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:
        [UIAlertAction
            actionWithTitle:@"Aceptar"
            style:UIAlertActionStyleDefault
            handler:nil]];

    [self presentViewController:alert
                      animated:YES
                    completion:nil];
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
