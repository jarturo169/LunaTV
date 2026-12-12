
#import <UIKit/UIKit.h>
#include "luna/amazon_auth.hpp"

@interface LunaTVController : UIViewController
@end

@implementation LunaTVController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor =
        [UIColor colorWithRed:0.09
                        green:0.06
                         blue:0.16
                        alpha:1.0];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"LunaTV";
    title.font = [UIFont boldSystemFontOfSize:100];
    title.textColor = UIColor.whiteColor;

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.text = @"Amazon Luna para Apple TV";
    subtitle.font = [UIFont systemFontOfSize:38];
    subtitle.textColor = UIColor.lightGrayColor;

    const auto &market =
        lunanx::luna::FindAmazonMarket("es");

    NSString *region =
        [NSString stringWithUTF8String:
            market.native_name.c_str()];

    UILabel *status = [[UILabel alloc] init];
    status.text = @"Nucleo disponible";
    status.font = [UIFont systemFontOfSize:32];
    status.textColor = UIColor.systemGreenColor;

    UILabel *country = [[UILabel alloc] init];
    country.text = [NSString
        stringWithFormat:@"Region: %@", region];
    country.font = [UIFont systemFontOfSize:30];
    country.textColor = UIColor.whiteColor;

    UILabel *version = [[UILabel alloc] init];
    version.text = @"LunaTV v0.1";
    version.textColor = UIColor.lightGrayColor;

    UIStackView *stack = [[UIStackView alloc]
        initWithArrangedSubviews:@[
            title, subtitle, status, country, version
        ]];

    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 28;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    [self.view addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor
            constraintEqualToAnchor:self.view.centerXAnchor],
        [stack.centerYAnchor
            constraintEqualToAnchor:self.view.centerYAnchor]
    ]];
}

@end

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
            argc, argv, nil,
            NSStringFromClass(
                LunaTVAppDelegate.class));
    }
}
