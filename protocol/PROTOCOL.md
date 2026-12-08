# Controlla wire protocol (v1)

Transport: a single TCP connection wrapped in TLS 1.2+ (the host uses a self-signed
certificate, which the client pins on first use by SHA-256 fingerprint of its DER).
Default port **47800**; Bonjour service type **`_controlla._tcp`**.

## Framing

Every message is:

```
u32  length   (little-endian; number of bytes that follow = 1 + payload)
u8   type
...  payload
```

Maximum frame length is 16 MiB. All integers are little-endian. Strings are
`u16 byteCount` + UTF-8 bytes. Blobs are `u32 byteCount` + bytes. Floats are IEEE-754 `f32`.

## Messages

| type | name            | direction     | payload |
|-----:|-----------------|---------------|---------|
| 0x01 | Hello           | both          | `u16 version`, `string deviceName`, `u8 flags` (bit0 = supports HEVC) |
| 0x02 | AuthRequest     | client → host | `string username`, `string password` |
| 0x03 | AuthResult      | host → client | `u8 ok`, `string reason` |
| 0x04 | Notice          | host → client | `string text` (human-readable status, e.g. missing permission) |
| 0x10 | DisplayRequest  | client → host | `u32 widthPx`, `u32 heightPx`, `u8 scale` (1/2/3), `u8 orientation` (0 portrait, 1 landscape), `u8 arrangement` (0 right of, 1 left of, 2 above the main display; optional, defaults to 0) |
| 0x11 | VideoConfig     | host → client | `u32 width`, `u32 height`, `u8 codec` (1 = H.264, 2 = HEVC), `u8 count`, `count × blob parameterSet` |
| 0x12 | VideoFrame      | host → client | `u64 ptsMicros`, `u8 keyframe`, `blob data` (AVCC: 4-byte big-endian length-prefixed NAL units) |
| 0x13 | RequestKeyframe | client → host | – |
| 0x14 | DisplayLayout   | host → client | `f32 x`, `f32 y`, `f32 width`, `f32 height`, `f32 unionWidth`, `f32 unionHeight` (the phone display's rectangle within the union of all displays, in pixels) |
| 0x20 | Pointer         | client → host | `u8 kind` (0 move, 1 down, 2 up), `f32 x`, `f32 y` (normalized 0…1 within the streamed display), `u8 button` (0 left, 1 right, 2 middle) |
| 0x21 | Scroll          | client → host | `f32 dx`, `f32 dy` (points; positive dy scrolls content down/“up” wheel) |
| 0x22 | Key             | client → host | `u16 hidUsage` (USB HID keyboard page 0x07), `u8 down` |
| 0x23 | Text            | client → host | `string text` |
| 0x30 | Ping            | both          | `u64 timestampMicros` |
| 0x31 | Pong            | both          | `u64 timestampMicros` (echoed) |
| 0x3F | Bye             | both          | `string reason` |

## Session flow

1. TLS handshake; the client checks the pinned fingerprint (asks the user on first use).
2. Both sides send `Hello`.
3. Client sends `AuthRequest` with a local macOS account's short name and password.
   The host verifies it with OpenDirectory and replies with `AuthResult`. Until a
   successful `AuthResult`, the host ignores every other message. After 5 failed attempts
   from one IP address, that address is locked out for 60 seconds.
4. Client sends `DisplayRequest` with its screen size in physical pixels for the current
   orientation. The host creates (or resizes) a virtual display to match, places it beside
   the Mac's main display as an extra screen (`arrangement`), and starts
   streaming: `VideoConfig` followed by `VideoFrame`s (first one is a keyframe).
5. On every rotation the client sends a new `DisplayRequest`; the host resizes the virtual
   display and sends a new `VideoConfig` + keyframe.
6. Input messages may be sent at any time after authentication.
