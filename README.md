# Controlla — control your Mac from your iPhone

The iPhone app connects straight to macOS's **built-in Screen Sharing**
(System Settings › General › Sharing › Screen Sharing). Nothing is installed on the Mac.

## What it does
- **Resolution follows the phone.** The Mac renders a virtual display at the iPhone's size, which
  replaces the Mac's own screen while you're connected. Rotating the phone or changing
  *Text Size* (Larger Text / Default / More Space) resizes it.
- **Fast, smooth picture.** The app uses Screen Sharing's High Performance mode: the Mac sends
  hardware-encoded video at 60 fps, which the iPhone decodes in hardware.
- **HDR.** The Mac renders the display in HDR and sends 10-bit HEVC, shown in HDR on iPhones whose
  screen supports it. If the iPhone can't decode the Mac's HEVC, the app falls back to H.264 on its
  own.
- **A pointer that keeps up.** The iPhone draws the Mac's pointer itself, so it moves with your finger
  instead of a moment behind it.
- **Sound.** The Mac's audio plays on the iPhone.
- **The Mac's screen comes back.** Disconnecting, or leaving the app, ends the session cleanly, and
  the Mac's own screen turns back on. Reopening the app reconnects with the same login.
- **Touch and keyboard.** Direct touch or trackpad mode, pinch to zoom, two-finger scroll, and
  an on-screen or hardware keyboard (Command = ⌘, Option = ⌥).

## Settings
The gear on the Mac list, or *Settings…* in the in-session menu:

| Setting | Default | Notes |
|---|---|---|
| HDR | On | Off saves battery and bandwidth. Unavailable on non-HDR screens. |
| Play Mac Sound | On | Mutes the Mac's audio on the iPhone when off. |
| Text Size | Default | Larger Text, Default or More Space. Sets how many Mac pixels each iPhone point gets. |

## How it works
1. **Discovery:** Bonjour (`_rfb._tcp`), or a Mac added by address (port 5900).
2. **Login:** the Mac account's username and password, using Apple's Diffie-Hellman login (RFB
   security type 30). The password is never sent in clear text. It can be saved in the iPhone's
   Keychain on this device only.
3. **Encryption:** Apple's record layer (AES-128-CBC with SHA-1 integrity) protects the rest of the
   session.
4. **Display:** `SetDisplayConfiguration` asks for a dynamic virtual display at the phone's size,
   with the HDR flag when HDR is on.
5. **Media:** the Mac announces two UDP ports. The app answers with an offer (H.264 + HEVC, the
   picture size, HDR and SRTP keys). The video, and AAC-ELD sound (48 kHz stereo, 10 ms
   packets), then arrive over SRTP (AES-256 counter mode, HMAC-SHA1).
   - The app sends back the RTCP the Mac expects: receiver reports, rate reports every 50 ms,
     and a keyframe request after any loss. A missing packet gets 15 ms to turn up before it counts
     as lost, because Wi-Fi often delivers packets out of order.
   - The offer asks the Mac to leave its pointer out of the video. The Mac sends the pointer's shape
     over the login connection, and the phone draws it where the finger last put it.
6. **Display on the phone:** VideoToolbox decodes the video into an `AVSampleBufferDisplayLayer`
   (HDR capable). The sound is decoded with AudioToolbox and played through `AVAudioEngine`
   behind a 60–240 ms jitter cushion.
7. **Fallback:** Macs that can't make a virtual display get the classic ZRLE framebuffer of their
   own screen.

The protocol details came from public reverse-engineering notes (Marionette's and remotex's docs).
The code is this project's own.

## Requirements
- A Mac with Screen Sharing on, whose account is allowed to use it.
- An iPhone on iOS 17 or later, on the same network. Internet access is planned.
- Virtual displays and High Performance mode need a recent macOS (Apple silicon). Older Macs
  fall back to showing their own screen.

## Layout
- `ios/`: the iPhone app (XcodeGen `project.yml`).
  - `ios/Controlla/RFB/RFBClient.swift`: the Screen Sharing protocol (login, encryption, display, input).
  - `ios/Controlla/RFB/MediaOffer.swift` / `MediaSession.swift`: the High Performance stream.
  - `ios/Controlla/RFB/AudioPlayer.swift`: AAC-ELD decoding and playback.
  - `ios/Controlla/FrameRenderer.swift`: puts the picture on screen.
  - `ios/Controlla/RemotePointer.swift`: the Mac's pointer, as the phone draws it.
  - `ios/Controlla/ConnectionManager.swift`: session lifecycle, settings, background/resume.
- `shared/ControllaKit/Sources/ControllaRFB/`: the client's number crunching (login maths, packet
  decryption and order, pointer shapes). It is always compiled optimised: in a plain Debug build the
  login alone takes over 5 seconds on an iPhone. `swift test` in `shared/ControllaKit` tests it.
- `mac/`, `shared/`, `protocol/`: the earlier custom-helper prototype. The iPhone app no longer
  uses them, apart from a few input types it borrows from `shared/ControllaKit`.
- `tools/vnc_probe.py`: a diagnostic probe for the Mac's Screen Sharing server.

## Build and install
```
cd ios && xcodegen generate
xcodebuild -project Controlla.xcodeproj -scheme Controlla -destination 'generic/platform=iOS' -configuration Release -derivedDataPath build -allowProvisioningUpdates build
xcrun devicectl device install app --device <iPhone UDID> build/Build/Products/Release-iphoneos/Controlla.app
```
