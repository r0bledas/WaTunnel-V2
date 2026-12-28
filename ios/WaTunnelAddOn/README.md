# WaTunnelAddOn.framework (Native LiveContainer UIAddOn)

No separate IPA required. Uses LiveContainer's native `LCUITweakHelper` / `Tweaks/UIAddOns/` plugin architecture to add a built-in **WaTunnel** tab and Settings page directly inside LiveContainer.

## How It Works
- **`WaTunnelAddOn.framework`** (placed in `Tweaks/UIAddOns/`): loads into LiveContainer's host UI, registers a native **WaTunnel** tab, and runs `WaTunnelCore` (`whatsmeow` + WAH2 + local `127.0.0.1:8080` HTTP/CONNECT/SOCKS5 proxy + disk cache).
- **`WaProxyHook.dylib`** (placed in `Tweaks/`): pure Objective-C tweak injected into guest apps launched via LiveContainer **Multitask** mode (`LiveProcess`), routing their `NSURLSession` + `WKWebView` traffic to `127.0.0.1:8080` while LiveContainer's host process keeps the tunnel running.

## Install Steps in LiveContainer
1. Unzip `WaTunnelAddOn.framework.zip` and copy `WaTunnelAddOn.framework` into LiveContainer's `Tweaks/UIAddOns/` folder (via Files app -> On My iPhone -> LiveContainer -> Data -> Tweaks -> UIAddOns).
2. Import `WaProxyHook.dylib` into LiveContainer's `Tweaks/` folder (for the guest apps you want tunneled).
3. Restart LiveContainer -> open the new **WaTunnel** tab -> link WhatsApp via phone pairing code -> tap **Start WaTunnel**.
4. Launch any guest app in **Multitask** mode (with `WaProxyHook.dylib` enabled) — it now connects over your zero-rated WhatsApp tunnel.
