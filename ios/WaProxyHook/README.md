# WaProxyHook.dylib (LiveContainer iOS Tweak)

Pure Objective-C tweak (zero Go/Rust runtime, zero `SIGURG` signal conflicts) that routes guest app `NSURLSession` and `WKWebView` traffic inside LiveContainer to `127.0.0.1:8080` (served by `WaTunnelApp`).

## What It Hooks
1. `NSURLSessionConfiguration` (`defaultSessionConfiguration` / `ephemeralSessionConfiguration`)
   - Sets `connectionProxyDictionary` -> `127.0.0.1:8080`
   - Sets iOS 17+ `proxyConfigurations` (`nw_proxy_config_create_http_connect`)
   - Disables QUIC/HTTP3 (`assumesHTTP3Capable = NO`) so UDP 443 never leaks or stalls
2. `WKWebsiteDataStore` (`defaultDataStore` / `nonPersistentDataStore`)
   - Sets iOS 17+ `proxyConfigurations` -> `127.0.0.1:8080`
3. Loop safety: excludes `localhost`, `127.0.0.1`, `.local`, `whatsapp.net`, `whatsapp.com`, and `cdn.whatsapp.net`.

## Build (macOS + Xcode)
```bash
chmod +x build_dylib.sh
./build_dylib.sh
```
Or download the prebuilt `WaProxyHook.dylib` artifact from GitHub Actions.

## Install in LiveContainer
1. Open LiveContainer -> Settings -> Tweaks (`LCTweaksView`).
2. Import `WaProxyHook.dylib` into a tweak folder (or root Tweaks folder to apply globally).
3. Launch `WaTunnelApp` in a LiveContainer multitasking slot (or background/companion container) so `127.0.0.1:8080` is listening.
4. Launch any guest app with `WaProxyHook.dylib` enabled — its HTTP/HTTPS and `WKWebView` traffic now rides your zero-rated WhatsApp tunnel.

## Optional NSUserDefaults Overrides
- `WaProxyEnabled` (BOOL, default `YES`)
- `WaProxyHost` (String, default `127.0.0.1`)
- `WaProxyPort` (Int, default `8080`)
