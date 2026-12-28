# macOS Extended Display Sender

macOS background app that works with LOCachy computers in two ways. Both use the same pairing.

- **Extended display**: a LOCachy computer that has Extended display (`extdisplay`) open is a display of this Mac. At the same time its own screen can be shown in a window on the Mac, if the switches on both sides are on.
- **Send mode**: a LOCachy computer that has send mode open only sends its screen, and the Mac shows it in a window. It is not a display of the Mac meanwhile.

In this document, "receiver" means the LOCachy computer in either way.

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

While Extended display or send mode is open on a LOCachy computer, the background service finds it over Thunderbolt/USB4 (directly or through hubs, docks, and daisy chains) and on the local network. Extended display uses the network only with the receiver's LAN option on; send mode uses a wired network without it, and Wi-Fi only with it. For network use, pair the Mac once: by code (see below), by letting the receiver remember it over the cable, or by importing a pairing token. Both ends need IPv6 link-local connectivity on the same Wi-Fi or Ethernet network. If macOS denies discovery, allow the app in **System Settings → Privacy & Security → Local Network**.

## Connection Protocol v2

Both ends must support `locachy-extdisplay-v2`; the sender does not fall back to v1. The connection uses only TLS 1.2 with `ECDHE-PSK-CHACHA20-POLY1305` (`0xCCAC`). Each connection negotiates fresh encryption keys without certificates. macOS turns off session tickets and resumption; LOCachy also checks that the handshake was not resumed. Display and input messages are unchanged.

Bonjour TXT records use `pv=4`: a random value (`n`) and optional tags (`t0`–`t2`) let the sender find a stored key without the receiver broadcasting its host ID. A paired sender uses a fresh PSK identity, derived from its key and a new random value, on every connection. If no stored key matches and the cable advertisement includes a one-time `code`, the sender connects with identity `locachy-session` and does not save that code. On the local network the sender ignores `code` and only connects if a tag matches a saved credential. While a receiver's pairing window is open, its network advertisement also carries `pair=1` and the receiver's name; the cable advertisement never does. The field `o` says what the receiver offers, one letter each: `d`, it is a display; `s`, its screen can be shown; `n`, it wants to be shown now. Extended display that allows showing the screen sends `o=ds`, and send mode sends `o=sn`; without `o` the receiver is only a display. Letters and fields the Mac does not know are ignored; versions 0.8.x of this app instead skip an advertisement with a field they do not know and no longer find a LOCachy computer that sends `o`, so update every Mac first. The connection is bound to the Wi-Fi or Ethernet interface on which Bonjour resolved the receiver; it does not use cellular, loopback, VPN interfaces or paths macOS classifies as expensive.

## Pairing by Code and Remembering

Pairing is the same for Extended display and send mode, and a receiver paired in one is paired in the other.

- **Pair by code on the network**: Press **P** on the receiver's setup screen. It shows an 8-digit code such as `1234 5678` and keeps a pairing window open for two minutes. The Mac lists that receiver as **NAME (not verified)**: the name comes from the network advertisement, which nobody has authenticated yet. Choose **Pair with NAME…** in the window or in the receiver's menu-bar submenu and type the code, with or without the space. The receiver then asks its person to confirm this Mac's name. Once accepted, both ends store the same credential, and the Mac connects to the receiver as a paired receiver.
  - The code never travels on the network. The Mac and the receiver run SPAKE2+ (RFC 9383, suite `P256-SHA256`, through Botan's C library) over a plain TCP connection to the receiver's network port, using the advertisement's random value as salt. The key derivation (Argon2id) runs in the background. The Mac's name and the receiver's answer are sealed with ChaCha20-Poly1305 under keys derived from the shared SPAKE2+ secret. The receiver generates the 16-byte key it grants; that key is not derived from the code.
  - What the Mac reports: "The code did not match" (type it again), "NAME refused the pairing", "The pairing window on the receiver closed", and "Another host is pairing; try again". The receiver counts every attempt and shows its limit on its own screen; once it closes the window, the next attempt on the Mac reports that the window closed.
  - The Mac introduces itself by its computer name (**System Settings → General → Sharing**). The name is transliterated to printable ASCII, shortened to 64 characters, and replaced by `Mac` when nothing printable remains.
  - Command line: `--pair-code -` reads the 8 digits from stdin (a terminal gets a prompt without echo). It looks for the one open pairing window on the network, pairs with it, and stores the credential. `--interface IFACE` limits the search to one Wi-Fi or Ethernet interface:
    ```sh
    locachy-macos-sender --pair-code -
    ```
  - Before pairing, the Mac checks that the loaded Botan provides the SPAKE2+ interface of Botan 3.13. If it does not, the Mac names the installed version instead of pairing.
- **Remember over the cable**: When a Mac that is not paired connects over the cable with the receiver's one-time session code, the person at the receiver can choose to remember it (**R** during the countdown). The Mac answers with its name. Once the person accepts, the Mac stores the credential it receives and shows "Remembered by NAME". The running cable connection carries on unchanged; later connections, on the cable or the network, use the stored credential. While that cable connection lasts, the Mac does not open a second connection to the same receiver over the network. In send mode the session code is good for this pairing only: the receiver asks for the name in the same way, and as soon as the Mac has stored the credential it connects again as a paired computer and shows the screen.
- **Forget closes live connections**: Forgetting a receiver (the **Forget** button or `--forget-peer`) closes every connection made with that credential, on the cable and on the network.

## Multi-Display Sessions and Persistent Pairing

- **Cable takes priority**: The connection window and menu show one row per paired receiver, labeled **cable**, **wired network** or **wireless network**. When the same receiver becomes available on a cable, the Mac opens the cable connection and the receiver retires its network connection. An active virtual display is torn down and recreated with the same persistent identity when the panel is unchanged; the handoff is not seamless. After the cable is gone, the Mac can reconnect on the network if the paired receiver is still advertised there. On the network, the receiver marks the advertisement on its Wi-Fi interface with `w=1`: together with the type macOS reports for each of the Mac's own interfaces, this tells the Mac how much of a path is Wi-Fi. A path that is wired at both ends comes first, then one with Wi-Fi at one end, then Wi-Fi at both; the last two are both labeled **wireless network**. A Mac with Ethernet and Wi-Fi therefore uses its Ethernet, and moves there the same way when Ethernet appears later. Moving between two of the Mac's own interfaces while the picture is shown needs LOCachy with the same change on the receiver; an older one stays on the first path until it ends. When a receiver's cable or network path does not answer (the connection times out, is refused or is unreachable), the Mac connects at once on that receiver's next path and logs a line such as "Cable path to NAME on en5 did not answer; using the wired network on en7". It tries the better path again when its advertisement returns, when the Thunderbolt or network links change, or after 30 seconds, and keeps the working connection if that try fails.
- **Simultaneous receivers**: Discovery stays active while displays are streaming, so plugging in a second or third LOCachy receiver brings up its own independent virtual display, capture stream, and VideoToolbox encoder. When attaching a new virtual display while another virtual display is already active, the sender briefly drains and recreates active virtual displays together before starting their `SCStream` captures to work around macOS ScreenCaptureKit virtual-display stream confusion (`FB17797423`), keeping existing TLS connections and encoders intact. When two receivers share one Mac Thunderbolt port through a hub or dock, macOS sends only to the one that connected last. The Mac reaches the other one over the network when it is paired and on the same network; otherwise plug it into a separate Mac Thunderbolt port.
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

## A LOCachy Computer's Screen on the Mac

The Mac shows the screen of a paired LOCachy computer in a window, and keyboard and pointer in that window go to that computer. This needs neither Screen Recording nor Accessibility permission.

### While Extended Display Is Open

There is one switch on each side. Both are off at first, and both are remembered.

- On the LOCachy computer, **Allow paired computers to show this screen** (key **S** on the Extended display panel, or in Settings) only allows it.
- On the Mac, **Show NAME's screen** starts it and ends it. It is in the receiver's menu-bar submenu and, for the selected receiver, in the connection window. **Sound** is beside it (see below).

While both are on, the window opens whenever the receiver has Extended display open, also after this app or either computer was restarted. The extended display itself connects as always, whatever the switches say. Closing the window while it shows the screen (or says that the receiver is locked) turns the Mac's switch off. Forgetting the receiver also forgets its switch.

### Send Mode

- **The window opens by itself** when send mode is opened on a paired LOCachy computer, whatever **Show NAME's screen** says. The switch is not changed by it.
- **Closing the window** ends it until send mode is opened again on that computer, or until you turn **Show NAME's screen** on. If the switch was on, closing the window also turns it off.
- **One computer at a time**: while the LOCachy computer shows its screen on another computer, there is no window here. The menu says "showing its screen on NAME", the connection is kept, and the window opens when this Mac is chosen there. While no computer is chosen, the menu says "waiting to be chosen there".
- **No extended display**: the Mac never uses a computer in send mode as a display. The menu says "in send mode, no extended display".
- **A Mac that is not paired yet**: over the network, pair it by code; over the cable, accept it on the LOCachy computer (see above). The window then opens by itself.

### The Window

- **What is in front there is what you see**: home, the shared desktop or gaming mode. When that changes, the window stays as it is, with its size, full screen and a captured pointer.
- **Pixel for pixel**: the picture is not scaled. Dragging the window's edge asks the receiver for a desktop of that size, and full screen for one that fills the Mac's screen. The window grows no larger than the largest picture the receiver's GPU encodes, which the receiver reports; only full screen on a Mac screen with more pixels than that enlarges the picture. The receiver sends at most as many pictures a second as the screen the window is on can show.
- **Exact pixels on a scaled Mac screen**: one pixel of the picture is one pixel of the image macOS draws for its screen. macOS resizes that image afterwards when **System Settings → Displays** uses a resolution that does not fit the panel. For exact pixels, choose the resolution that is half the panel's width and height in pixels (2x), or the panel's own (1x). The default is one of these on many screens but not on all: a 2560 × 1600 panel that shows 1440 × 900 by default is scaled, and its exact choices are 1280 × 800 and 2560 × 1600.
- **Shortcuts**: **Control-Option-Command-C** captures the pointer in the window or releases it (for games), and **Control-Command-F** turns full screen on or off. Every other Command shortcut that macOS does not take itself goes to the LOCachy computer.
- **Sound** comes with the picture and plays on the Mac's current sound output, also after you choose another one. The switch **Sound** turns it off and on for each receiver; it is on at first and is remembered. It silences only the Mac: a receiver that plays its sound here instead of on its own speakers stays silent too. Without a window, or while the receiver is locked, there is no sound. The Mac keeps about 20 ms of sound in reserve. When sound arrives too late and breaks off, the reserve grows by up to 20 ms at a time, to 200 ms at most, and then shrinks again slowly.
- **Least delay in full screen**: a picture is drawn as soon as it is decoded. In full screen it is normally on the screen at the next refresh; in a window it usually takes one refresh more, because macOS puts the windows together first. For games, use full screen with the pointer captured.
- **Opening by itself**: a window that no click opened appears once there is something to see, in front of the others but without taking the keyboard, and not in full screen. The app is in the Dock while such a window is open.
- **When the connection ends without you**, for example because a cable was pulled out, the window waits and says why, and the Mac connects again in the same window as soon as the receiver offers its screen. While the receiver offers it but does not answer or cannot show it, the delays between tries grow as for a display. If you close the window while it only waits, the Mac goes on trying without it, and the window comes back when there is something to see. When send mode is left on the LOCachy computer, the window closes, unless the Mac's switch is on; when only the link is gone, it waits.
- **What it waits for** is also in the menu and the connection window, for example "NAME does not allow showing its screen at the moment" or "Another computer is viewing NAME". If the receiver no longer accepts this Mac's pairing, the Mac does not try again until you pair it again or choose **Connect again**.
- **Cable first here too**: the order is the same as for the extended display: the cable, then the network path with the least Wi-Fi. When a better path appears, the window stays where it is and connects again on the new path. While a picture is running, the Mac does not leave it for a path that did not answer before, until that path is advertised anew or the links change.
- **How fast it is**: while pictures come, the app logs one line every 10 seconds and one at the end, for example `View of NAME: 59.9 pictures a second in 10.0 s (600 received, 1 dropped), received to shown 20.0 ms (worst 50.0), decoding 5.0 ms, hevc 3024 x 1964 decoded in hardware, Thunderbolt, 0 sound underruns`. "Received to shown" is the time from the arrival of the whole picture until it is on the Mac's screen, "decoding" the part of it that decoding takes; both are medians. An underrun is sound that broke off because it arrived too late.
- **Only paired computers**: a connection with the cable's one-time code never shows the receiver's screen. The Mac asks for the screen in its TLS identity (`v` instead of `p` before the random value), on a connection apart from the display's.

## Display Geometry and Input

The receiver reports its physical panel dimensions (`pixelsWide × pixelsHigh`, up to 8192 a side and 8192 × 4608 pixels), refresh rate (`displayMaxFrameRate`), sanitized `host` and `model` identifiers, exact hardware-backed video codecs (`hevc444`, `hevc420`, `h264`, or legacy `hevc`), and input capabilities (`touch`, `tablet`) in the authenticated handshake. From those panel dimensions, the sender automatically computes 5 proportional HiDPI scaling steps and synthetic physical geometry for **System Settings → Displays** (**Larger Text ↔ More Space**) across arbitrary mainstream resolutions and aspect ratios (defaulting to `1:1` HiDPI on high-density panels and `1:1` native on standard panels), and persists each machine's choice by `(host, model, pixelsWide × pixelsHigh)` in `~/Library/Application Support/LOCachy/display-modes.json`. Native `1:1` modes stream without rescaling; other scaled modes apply Apple's `MetalPerformanceShaders` (`MPSImageLanczosScale`, with CoreImage `CILanczosScaleTransform` fallback) in sRGB, then select the highest codec supported by both sides' hardware (`hevc444 → hevc → hevc420 → h264`) for real-time VideoToolbox hardware encoding. The Mac sends at most as many pictures a second as the receiver's panel shows, and never more than 60: the virtual display runs at 60 Hz.

A receiver can pace the video to its own speed, like VNC's pull pacing. When its hello carries `"frameAck":true`, it answers every video message with one `{"type":"frameShown"}` once it has shown or dropped that picture, and the sender keeps at most two video messages unacknowledged (one on the wire or decoding, one queued). While that window is full only the newest captured picture waits, and a keyframe request rides with the next picture sent; input, ping and other control messages are never held back. An acknowledgement that matches no sent video message ends the session with that reason. A receiver without `frameAck` gets the earlier behaviour, bounded only by the encoder and the network send queue. While pictures flow to a receiver with `frameAck`, the sender logs at most once every 10 seconds `Receiver NAME: shown F fps, frame round trip avg A ms (max M), window full W%` (round trip: from handing a video message to the network until its `frameShown`; window full: the share of captured pictures that waited for the window) and shows the same numbers in that receiver's status row; for a receiver without `frameAck` it logs once that round-trip numbers are unavailable. When the Mac shows a LOCachy computer's screen the roles are reversed: the Mac answers every picture once it is on its screen or was dropped, and the LOCachy computer has as many pictures under way as the delay it measures needs, from two to sixteen.

Keyboard input preserves physical 1:1 evdev scancodes so macOS applies its own active keyboard layout, input method, and modifier semantics natively:
- When the `locachy-hid-helper` LaunchDaemon and `Karabiner-DriverKit-VirtualHIDDevice` DriverKit extension are active, evdev keycodes are translated directly into USB HID Keyboard/Consumer usage reports and injected as a real virtual USB keyboard. `locachy-hid-helper` authenticates the connecting sender via kernel `audit_token`, active console user UID, executable path, and code-signing identifier (`org.locachy.extdisplay.sender`), and immediately sends an all-keys-released reset report if the sender disconnects.
- When the virtual HID driver is absent, not yet approved, or mismatched in protocol version, keyboard input automatically falls back to 1:1 physical evdev-to-`CGKeyCode` posting over `CGEventPost` (falling back to logical `keysym` mapping only for keys without a physical evdev mapping).

Relative mouse and trackpad input from LOCachy roam across all active Mac displays. When the receiver offers `"touch"` and `"tablet"`, multi-touch touchscreen gestures (tap, drag, long-press right-click, two-finger scroll, pinch zoom) and active stylus pen events (proximity, pen/eraser switching, pressure, X/Y tilt, hover, barrel buttons) map directly onto the extended display's bounds. When a display session ends, its virtual display is removed until the receiver starts another session.
