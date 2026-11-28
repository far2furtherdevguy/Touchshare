# TouchShare

Send any file between Android devices by touching them together - no NFC chip needed.

**Custom NFC** = BLE proximity (RSSI) + accelerometer tap sync + 19 kHz ultrasound.
After the touch: sender becomes a Wi-Fi Direct group owner (credentials derived from its BLE id),
receiver joins by name/passphrase, files stream over TCP in 64 KB chunks (no size limit, never loaded in RAM),
CRC32 per file, saved to MediaStore (Downloads / Pictures / Movies / Music > TouchShare).

## Build
Push to GitHub -> Actions -> "Build TouchShare APK" -> artifact `touchshare-apk`.
Requires Android 10+ (minSdk 29).

## Use
1. Both devices: Bluetooth + Wi-Fi on (Location on for Android 10-12), allow permissions.
2. Device A: Send -> choose files -> Next. Device B: Receive.
3. Touch them together (or tap "Connect" next to the device in the Nearby list).
4. Device B: Accept.

## Known limits
- Not encrypted beyond the Wi-Fi Direct WPA2 link; its passphrase is derived from the sender's BLE id.
- No resume after an interrupted transfer. Keep screens on (the app keeps them on during transfer).
