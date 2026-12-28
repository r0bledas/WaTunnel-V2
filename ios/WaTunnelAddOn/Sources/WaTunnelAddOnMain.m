// WaTunnelAddOnMain.m - Native LiveContainer UIAddOn entrypoint (Tweaks/UIAddOns/WaTunnelAddOn.framework).
//
// Registers a native "WaTunnel" tab and Settings page inside LiveContainer using LCUITweakHelper
// at runtime (no linking against LiveContainer host binaries).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>

@interface WaTunnelAddOnBridge : NSObject
+ (UIViewController *)makeTabViewController;
+ (UIViewController *)makeSettingsViewController;
@end

__attribute__((constructor))
static void WaTunnelAddOnConstructor(void) {
    // Prevent Go runtime SIGURG async-preemption signal collisions inside iOS host process
    setenv("GODEBUG", "asyncpreemptoff=1", 0);

    @autoreleasepool {
        Class helperCls = objc_getClass("LCUITweakHelper");
        if (!helperCls) {
            NSLog(@"[WaTunnelAddOn] LCUITweakHelper not found (not running in LiveContainer UI host); skipping tab registration");
            return;
        }

        SEL tabSel = @selector(registerTabBarItem:tag:tabBarText:tabBarSystemImage:);
        if ([helperCls respondsToSelector:tabSel]) {
            UIViewController *(^tabBuilder)(void) = ^UIViewController *{
                Class bridgeCls = objc_getClass("WaTunnelAddOnBridge");
                if (!bridgeCls) {
                    return [UIViewController new];
                }
                return ((UIViewController *(*)(id, SEL))objc_msgSend)(bridgeCls, @selector(makeTabViewController));
            };
            ((void (*)(id, SEL, id, NSString *, NSString *, NSString *))objc_msgSend)(
                helperCls,
                tabSel,
                tabBuilder,
                @"watunnel",
                @"WaTunnel",
                @"network"
            );
        }

        SEL settingsSel = @selector(registerSettingsPage:);
        if ([helperCls respondsToSelector:settingsSel]) {
            UIViewController *(^settingsBuilder)(void) = ^UIViewController *{
                Class bridgeCls = objc_getClass("WaTunnelAddOnBridge");
                if (!bridgeCls) {
                    return [UIViewController new];
                }
                return ((UIViewController *(*)(id, SEL))objc_msgSend)(bridgeCls, @selector(makeSettingsViewController));
            };
            ((void (*)(id, SEL, id))objc_msgSend)(helperCls, settingsSel, settingsBuilder);
        }

        NSLog(@"[WaTunnelAddOn] Registered native WaTunnel tab & settings page in LiveContainer");
    }
}
