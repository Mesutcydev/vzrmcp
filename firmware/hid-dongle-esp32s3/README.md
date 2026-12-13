# Optional Consumer BLE/USB-C HID Bridge Protocol (`PL` Wire Frame)

This firmware specification pairs with `PhoneUseReplayKit` (`HIDCommand.encodeFrame()`) to provide **App-Store-safe physical input** on stock iPhones without Developer Mode or a Mac:

| Opcode | Name | Payload | Behavior |
| :--- | :--- | :--- | :--- |
| `0x01` | `homePointer` | *(none)* | Re-homes AssistiveTouch pointer to `(0, 0)` |
| `0x02` | `tapNormalized` | `u16 x`, `u16 y` (big-endian, `0..1000`) | Moves pointer and emits click |
| `0x03` | `swipeNormalized` | `u16 fx, fy, tx, ty, dur_ms` | Smooth interpolated drag gesture |
| `0x04` | `typeASCII` | `u8 len`, `len` UTF-8/ASCII bytes | Emits HID keyboard report sequence |
| `0x05` | `parkKeyboard` | *(none)* | Releases BLE keyboard profile so iOS on-screen keyboard returns immediately |

Magic frame prefix: `0x50 0x4C` (`"PL"`).
