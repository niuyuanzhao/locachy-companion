# macOS Extended Display Sender

macOS background sender for the LOCachy `extdisplay` receiver.

## Installation and Service

Install from the `niuyuanzhao/locachy` Homebrew tap. To enable true kernel-level virtual USB keyboard passthrough (hardware modifier holds, system hotkeys, secure input fields), install the `locachy-virtual-hid` Cask (which pulls in the pinned `karabiner-driverkit-virtualhiddevice` DriverKit extension and installs the root `locachy-hid-helper` LaunchDaemon alongside the sender formula):

```sh
brew tap niuyuanzhao/locachy
brew install --cask locachy-virtual-hid
brew services start locachy-macos-sender
```

To install only the user-space sender without DriverKit (using physical 1:1 evdev-to-macOS keycode passthrough over `CGEventPost`):

```sh
brew install niuyuanzhao/locachy/locachy-macos-sender
brew services start locachy-macos-sender
```

On the first run:
- Grant **Screen Recording** and **Accessibility** to `LOCachy Extended Display` in **System Settings → Privacy & Security**.
- To preserve those permissions across future `brew upgrade` runs, the formula signs the installed `.app` with a local self-signed identity stored in `$(brew --prefix)/var/locachy/` (`signing.keychain-db` and `0600` `signing.pass`). `post_install` reuses that same certificate on every upgrade. If it prints a `warning:` about the signing keychain (for example on a brand-new Mac where no keychain exists yet), run this once outside Homebrew, then run `brew reinstall niuyuanzhao/locachy/locachy-macos-sender`:
  ```sh
  sh "$(brew --prefix)/opt/locachy-macos-sender/share/locachy-macos-sender/build.sh" --sign \
    "$(brew --prefix)/bin/locachy-macos-sender" \
    "$(brew --prefix)/opt/locachy-macos-sender/LOCachy Extended Display.app" \
    "$(brew --prefix)/var/locachy" \
    "$(brew --prefix)/opt/locachy-macos-sender/libexec/locachy-hid-helper"
  ```
- When `locachy-virtual-hid` is installed, approve the **Karabiner-DriverKit-VirtualHIDDevice** driver extension in **System Settings → Login Items & Extensions → Driver Extensions** (or **Privacy & Security**). Until approved, keyboard input automatically falls back to physical 1:1 `CGEventPost` without interruption.

The formula also installs Botan (3.13 or later), whose C library provides SPAKE2+ for pairing by code.

When `extdisplay` is open, the background service continuously discovers receivers over Thunderbolt/USB4 (directly or through hubs, docks, and daisy chains) and on the local network. For network use, enable the receiver's LAN option and pair the Mac once: by code (see below), by letting the receiver remember it over the cable, or by importing a pairing token. Both ends need IPv6 link-local connectivity on the same Wi-Fi or Ethernet network. If macOS denies discovery, allow the app in **System Settings → Privacy & Security → Local Network**.

## Connection Protocol v2

Both ends must support `locachy-extdisplay-v2`; the sender does not fall back to v1. The connection uses only TLS 1.2 with `ECDHE-PSK-CHACHA20-POLY1305` (`0xCCAC`). Each connection negotiates fresh encryption keys without certificates. macOS turns off session tickets and resumption; LOCachy also checks that the handshake was not resumed. Display and input messages are unchanged.

Bonjour TXT records use `pv=4`: a random value (`n`) and optional tags (`t0`–`t2`) let the sender find a stored key without the receiver broadcasting its host ID. A paired sender uses a fresh PSK identity, derived from its key and a new random value, on every connection. If no stored key matches and the cable advertisement includes a one-time `code`, the sender connects with identity `locachy-session` and does not save that code. On the local network the sender ignores `code` and only connects if a tag matches a saved credential. While a receiver's pairing window is open, its network advertisement also carries `pair=1` and the receiver's name; the cable advertisement never does. The connection is bound to the Wi-Fi or Ethernet interface on which Bonjour resolved the receiver; it does not use cellular, loopback, VPN interfaces or paths macOS classifies as expensive.

## Pairing by Code and Remembering

- **Pair by code on the network**: Press **P** on the receiver's setup screen. It shows an 8-digit code such as `1234 5678` and keeps a pairing window open for two minutes. The Mac lists that receiver as **NAME (not verified)**: the name comes from the network advertisement, which nobody has authenticated yet. Choose **Pair with NAME…** in the window or in the receiver's menu-bar submenu and type the code, with or without the space. The receiver then asks its person to confirm this Mac's name. Once accepted, both ends store the same credential, and the Mac connects to the receiver as a paired receiver.
  - The code never travels on the network. The Mac and the receiver run SPAKE2+ (RFC 9383, suite `P256-SHA256`, through Botan's C library) over a plain TCP connection to the receiver's network port, using the advertisement's random value as salt. The key derivation (Argon2id) runs in the background. The Mac's name and the receiver's answer are sealed with ChaCha20-Poly1305 under keys derived from the shared SPAKE2+ secret. The receiver generates the 16-byte key it grants; that key is not derived from the code.
  - What the Mac reports: "The code did not match" (type it again), "NAME refused the pairing", "The pairing window on the receiver closed", and "Another host is pairing; try again". The receiver counts every attempt and shows its limit on its own screen; once it closes the window, the next attempt on the Mac reports that the window closed.
  - The Mac introduces itself by its computer name (**System Settings → General → Sharing**). The name is transliterated to printable ASCII, shortened to 64 characters, and replaced by `Mac` when nothing printable remains.
  - Command line: `--pair-code -` reads the 8 digits from stdin (a terminal gets a prompt without echo). It looks for the one open pairing window on the network, pairs with it, and stores the credential. `--interface IFACE` limits the search to one Wi-Fi or Ethernet interface:
    ```sh
    locachy-macos-sender --pair-code -
    ```
  - Before pairing, the Mac checks that the loaded Botan provides the SPAKE2+ interface of Botan 3.13. If it does not, the Mac names the installed version instead of pairing.
- **Remember over the cable**: When a Mac that is not paired connects over the cable with the receiver's one-time session code, the person at the receiver can choose to remember it (**R** during the countdown). The Mac answers with its name. Once the person accepts, the Mac stores the credential it receives and shows "Remembered by NAME". The running cable connection carries on unchanged; later connections, on the cable or the network, use the stored credential. While that cable connection lasts, the Mac does not open a second connection to the same receiver over the network.
- **Forget closes live connections**: Forgetting a receiver (the **Forget** button or `--forget-peer`) closes every connection made with that credential, on the cable and on the network.

## Multi-Display Sessions and Persistent Pairing

- **Cable takes priority**: The connection window and menu show one row per paired receiver, labeled **cable**, **wired network** or **wireless network**. When the same receiver becomes available on a cable, the Mac opens the cable connection and the receiver retires its network connection. An active virtual display is torn down and recreated with the same persistent identity when the panel is unchanged; the handoff is not seamless. After the cable is gone, the Mac can reconnect on the network if the paired receiver is still advertised there. On the network, the receiver marks the advertisement on its Wi-Fi interface with `w=1`: the Mac prefers the receiver's wired address, moves a Wi-Fi connection there the same way when it appears, and uses Wi-Fi only while no wired address is advertised.
- **Simultaneous receivers**: Discovery stays active while displays are streaming, so plugging in a second or third LOCachy receiver brings up its own independent virtual display, capture stream, and VideoToolbox encoder. When attaching a new virtual display while another virtual display is already active, the sender briefly drains and recreates active virtual displays together before starting their `SCStream` captures to work around macOS ScreenCaptureKit virtual-display stream confusion (`FB17797423`), keeping existing TLS connections and encoders intact. If multiple hosts share one Mac Thunderbolt port through a hub or dock and macOS ThunderboltIP routes traffic to only one peer on that port, plug the second host into a separate Mac Thunderbolt port.
- **Choose what to show**: A receiver can keep the Mac connected while showing another host or waiting for someone to choose. The menu bar and the connection window show that status per receiver ("showing NAME" or "waiting to be chosen"); the Mac does not capture the screen or receive input from that receiver until selected. Open the receiver’s submenu and choose **Show here** to request that it show this Mac. Choose **Disconnect this display** while it is showing the Mac to stop using it without unplugging the cable. The Mac reconnects and waits rather than taking over again. If the receiver switches to another host, the menu shows who took over when that name is available.
- **Display sleep follows the Mac**: A connected extended display never keeps the Mac's own displays on. Connecting wakes them, as plugging in a monitor does; after that the Mac's **Lock Screen / Energy** display sleep settings apply as usual, and keyboard, pointer and touch input from a LOCachy receiver counts as user activity on the Mac. Each extended display follows the Mac's own screen: when the Mac's displays sleep or the Mac locks, a LOCachy receiver that supports it turns its panel off (an older receiver keeps its last picture), the connection stays up, and input from the receiver still reaches the Mac, so a key there wakes it; when the Mac's screen is back, the picture returns. The Mac does not enter idle system sleep while a receiver is connected, so the connection survives the displays sleeping.
- **Stable per-receiver display identity**: Each virtual display derives a deterministic non-zero `serialNum`, `productID` (`0x4C00–0x4CFF`), and display name (`LOCachy-<host>`, falling back to machine model or short `hostId` when the hostname is unset or `locachy`) from the receiver's `hostId` (or `host`, `model`, and panel size) with in-process collision avoidance. macOS WindowServer remembers each receiver's arrangement, resolution, HiDPI scaling, and color profile independently across reconnects.
- **Once-forever pairing (`peers.json`)**: Existing credentials in `~/Library/Application Support/LOCachy/peers.json` (mode `0600` in a `0700` directory, updated atomically) still work with an updated receiver. The `identity` field remains in the record for compatibility but is not sent in TLS. Importing or forgetting a credential rechecks current advertisements.
  - Import a pairing token from LOCachy via the GUI **Pair…** button or the CLI. The CLI reads the token from stdin so the long-lived secret never appears in the process list:
    ```sh
    printf '%s\n' 'locachy-pair://v1?host=<hostid>&id=<identity>&code=<CODE>&name=<label>' | locachy-macos-sender --pair-token -
    locachy-macos-sender --list-peers
    locachy-macos-sender --forget-peer <hostid>
    ```
  - If a receiver rejects a stored credential at TLS handshake time, automatic retries stop for that receiver and the window prompts you to re-pair instead of looping.
- **Coordinated multi-session input**: A single process-wide `InputCoordinator` owns the one `VirtualKeyboardClient` connection to `locachy-hid-helper`, merges held HID and fallback keys/modifiers across all active sessions, refcounts mouse buttons and shares cursor position across sessions, and assigns each session a distinct Quartz tablet device ID so cancelling or disconnecting one display never drops keys or drags held on another.

## Display Geometry and Input

The receiver reports its physical panel dimensions (`pixelsWide × pixelsHigh`), sanitized `host` and `model` identifiers, exact hardware-backed video codecs (`hevc444`, `hevc420`, `h264`, or legacy `hevc`), and input capabilities (`touch`, `tablet`) in the authenticated handshake. From those panel dimensions, the sender automatically computes 5 proportional HiDPI scaling steps and synthetic physical geometry for **System Settings → Displays** (**Larger Text ↔ More Space**) across arbitrary mainstream resolutions and aspect ratios (defaulting to `1:1` HiDPI on high-density panels and `1:1` native on standard panels), and persists each machine's choice by `(host, model, pixelsWide × pixelsHigh)` in `~/Library/Application Support/LOCachy/display-modes.json`. Native `1:1` modes stream without rescaling; other scaled modes apply Apple's `MetalPerformanceShaders` (`MPSImageLanczosScale`, with CoreImage `CILanczosScaleTransform` fallback) in sRGB, then select the highest codec supported by both sides' hardware (`hevc444 → hevc → hevc420 → h264`) for real-time VideoToolbox hardware encoding.

A receiver can pace the video to its own speed, like VNC's pull pacing. When its hello carries `"frameAck":true`, it answers every video message with one `{"type":"frameShown"}` once it has shown or dropped that picture, and the sender keeps at most two video messages unacknowledged (one on the wire or decoding, one queued). While that window is full only the newest captured picture waits, and a keyframe request rides with the next picture sent; input, ping and other control messages are never held back. An acknowledgement that matches no sent video message ends the session with that reason. A receiver without `frameAck` gets the earlier behaviour, bounded only by the encoder and the network send queue. While pictures flow to a receiver with `frameAck`, the sender logs at most once every 10 seconds `Receiver NAME: shown F fps, frame round trip avg A ms (max M), window full W%` (round trip: from handing a video message to the network until its `frameShown`; window full: the share of captured pictures that waited for the window) and shows the same numbers in that receiver's status row; for a receiver without `frameAck` it logs once that round-trip numbers are unavailable.

Keyboard input preserves physical 1:1 evdev scancodes so macOS applies its own active keyboard layout, input method, and modifier semantics natively:
- When the `locachy-hid-helper` LaunchDaemon and `Karabiner-DriverKit-VirtualHIDDevice` DriverKit extension are active, evdev keycodes are translated directly into USB HID Keyboard/Consumer usage reports and injected as a real virtual USB keyboard. `locachy-hid-helper` authenticates the connecting sender via kernel `audit_token`, active console user UID, executable path, and code-signing identifier (`org.locachy.extdisplay.sender`), and immediately sends an all-keys-released reset report if the sender disconnects.
- When the virtual HID driver is absent, not yet approved, or mismatched in protocol version, keyboard input automatically falls back to 1:1 physical evdev-to-`CGKeyCode` posting over `CGEventPost` (falling back to logical `keysym` mapping only for keys without a physical evdev mapping).

Relative mouse and trackpad input from LOCachy roam across all active Mac displays. When the receiver offers `"touch"` and `"tablet"`, multi-touch touchscreen gestures (tap, drag, long-press right-click, two-finger scroll, pinch zoom) and active stylus pen events (proximity, pen/eraser switching, pressure, X/Y tilt, hover, barrel buttons) map directly onto the extended display's bounds. When a display session ends, its virtual display is removed until the receiver starts another session.
