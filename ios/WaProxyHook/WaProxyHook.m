// WaProxyHook.m - Pure Objective-C LiveContainer tweak (zero Go/Rust runtime, zero signal conflicts).
//
// Redirects guest app NSURLSession + WKWebView (iOS 17+) traffic to a local HTTP/CONNECT proxy
// (default 127.0.0.1:8080) served by WaTunnelApp / WaTunnelEngine over zero-rated WhatsApp.
//
// Configuration via NSUserDefaults (optional):
//   WaProxyEnabled (BOOL, default YES)
//   WaProxyHost    (NSString, default @"127.0.0.1")
//   WaProxyPort    (NSInteger, default 8080)

#import <Foundation/Foundation.h>
#import <CFNetwork/CFNetwork.h>
#import <WebKit/WebKit.h>
#import <Network/Network.h>
#import <objc/runtime.h>

static NSString *WaProxyHost(void) {
    NSString *h = [[NSUserDefaults standardUserDefaults] stringForKey:@"WaProxyHost"];
    return (h.length > 0) ? h : @"127.0.0.1";
}

static NSInteger WaProxyPort(void) {
    NSInteger p = [[NSUserDefaults standardUserDefaults] integerForKey:@"WaProxyPort"];
    return (p > 0 && p <= 65535) ? p : 8080;
}

static BOOL WaProxyEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"WaProxyEnabled"] == nil) {
        return YES;
    }
    return [ud boolForKey:@"WaProxyEnabled"];
}

static NSDictionary *WaBuildProxyDict(void) {
    NSString *host = WaProxyHost();
    NSNumber *port = @(WaProxyPort());
    return @{
        (__bridge NSString *)kCFNetworkProxiesHTTPEnable: @YES,
        (__bridge NSString *)kCFNetworkProxiesHTTPProxy: host,
        (__bridge NSString *)kCFNetworkProxiesHTTPPort: port,
        (__bridge NSString *)kCFNetworkProxiesHTTPSEnable: @YES,
        (__bridge NSString *)kCFNetworkProxiesHTTPSProxy: host,
        (__bridge NSString *)kCFNetworkProxiesHTTPSPort: port,
        (__bridge NSString *)kCFNetworkProxiesExceptionsList: @[@"localhost", @"127.0.0.1", @"::1"],
    };
}

static NSArray *WaBuildNWProxyConfigs(void) {
    if (@available(iOS 17.0, *)) {
        NSString *host = WaProxyHost();
        NSString *portStr = [NSString stringWithFormat:@"%ld", (long)WaProxyPort()];
        nw_endpoint_t ep = nw_endpoint_create_host(host.UTF8String, portStr.UTF8String);
        if (!ep) return nil;
        nw_proxy_config_t cfg = nw_proxy_config_create_http_connect(ep, NULL);
        if (!cfg) return nil;
        nw_proxy_config_add_excluded_domain(cfg, "localhost");
        nw_proxy_config_add_excluded_domain(cfg, "127.0.0.1");
        nw_proxy_config_add_excluded_domain(cfg, ".local");
        // Keep direct WhatsApp transport excluded so companion apps never loop
        nw_proxy_config_add_excluded_domain(cfg, "whatsapp.net");
        nw_proxy_config_add_excluded_domain(cfg, "whatsapp.com");
        nw_proxy_config_add_excluded_domain(cfg, "cdn.whatsapp.net");
        return @[(__bridge id)cfg];
    }
    return nil;
}

static void WaApplyToSessionConfig(NSURLSessionConfiguration *config) {
    if (!config || !WaProxyEnabled()) return;
    config.connectionProxyDictionary = WaBuildProxyDict();
    // Disable QUIC / HTTP3 (UDP 443) so apps fall back cleanly to TCP/CONNECT through the proxy
    SEL http3Sel = @selector(setAssumesHTTP3Capable:);
    if ([config respondsToSelector:http3Sel]) {
        void (*fn)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))[config methodForSelector:http3Sel];
        fn(config, http3Sel, NO);
    }
    if (@available(iOS 17.0, *)) {
        SEL pcSel = @selector(setProxyConfigurations:);
        if ([config respondsToSelector:pcSel]) {
            NSArray *arr = WaBuildNWProxyConfigs();
            if (arr) {
                void (*fn)(id, SEL, NSArray *) = (void (*)(id, SEL, NSArray *))[config methodForSelector:pcSel];
                fn(config, pcSel, arr);
            }
        }
    }
}

static void WaApplyToWebDataStore(WKWebsiteDataStore *store) {
    if (!store || !WaProxyEnabled()) return;
    if (@available(iOS 17.0, *)) {
        SEL pcSel = @selector(setProxyConfigurations:);
        if ([store respondsToSelector:pcSel]) {
            NSArray *arr = WaBuildNWProxyConfigs();
            if (arr) {
                void (*fn)(id, SEL, NSArray *) = (void (*)(id, SEL, NSArray *))[store methodForSelector:pcSel];
                fn(store, pcSel, arr);
            }
        }
    }
}

static void WaSwizzleClassMethod(Class cls, SEL origSel, SEL swizSel) {
    Method orig = class_getClassMethod(cls, origSel);
    Method swiz = class_getClassMethod(cls, swizSel);
    if (orig && swiz) {
        method_exchangeImplementations(orig, swiz);
    }
}

@interface NSURLSessionConfiguration (WaProxyHook)
@end

@implementation NSURLSessionConfiguration (WaProxyHook)
+ (NSURLSessionConfiguration *)wa_defaultSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self wa_defaultSessionConfiguration];
    WaApplyToSessionConfig(cfg);
    return cfg;
}

+ (NSURLSessionConfiguration *)wa_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self wa_ephemeralSessionConfiguration];
    WaApplyToSessionConfig(cfg);
    return cfg;
}
@end

@interface WKWebsiteDataStore (WaProxyHook)
@end

@implementation WKWebsiteDataStore (WaProxyHook)
+ (WKWebsiteDataStore *)wa_defaultDataStore {
    WKWebsiteDataStore *store = [self wa_defaultDataStore];
    WaApplyToWebDataStore(store);
    return store;
}

+ (WKWebsiteDataStore *)wa_nonPersistentDataStore {
    WKWebsiteDataStore *store = [self wa_nonPersistentDataStore];
    WaApplyToWebDataStore(store);
    return store;
}
@end

__attribute__((constructor))
static void WaProxyHookInit(void) {
    @autoreleasepool {
        if (!WaProxyEnabled()) {
            NSLog(@"[WaProxyHook] Disabled via NSUserDefaults");
            return;
        }
        WaSwizzleClassMethod(NSURLSessionConfiguration.class,
                             @selector(defaultSessionConfiguration),
                             @selector(wa_defaultSessionConfiguration));
        WaSwizzleClassMethod(NSURLSessionConfiguration.class,
                             @selector(ephemeralSessionConfiguration),
                             @selector(wa_ephemeralSessionConfiguration));
        WaSwizzleClassMethod(WKWebsiteDataStore.class,
                             @selector(defaultDataStore),
                             @selector(wa_defaultDataStore));
        WaSwizzleClassMethod(WKWebsiteDataStore.class,
                             @selector(nonPersistentDataStore),
                             @selector(wa_nonPersistentDataStore));
        NSLog(@"[WaProxyHook] Active -> %@:%ld (QUIC/HTTP3 disabled, WhatsApp domains excluded)",
              WaProxyHost(), (long)WaProxyPort());
    }
}
