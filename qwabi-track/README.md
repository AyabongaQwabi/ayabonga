# Qwabi Track — Android app (React Native + Kotlin)

Android-only phone-protection and recovery client. TypeScript/React Native for the
owner-facing UI; a Kotlin Device Owner + foreground-service layer for the
system-level work React Native can't reach.

## What it does

Once enrolled and running, the native `ProtectionService` (a typed
`location|connectedDevice` foreground service with a permanent notification):

- posts a GPS/network fix **every 60 s** → dashboard `/api/v1/device/location`
- syncs + pulls lock/wipe/release commands **every 60 s** → `/api/v1/device/sync`
- scans nearby Wi-Fi (hashed BSSIDs) + BLE **every 180 s** → `/api/v1/device/scan`
- while **reported lost**, advertises a rotating, opaque BLE beacon; other enrolled
  phones that opt in relay sightings → `/api/v1/device/relay`

Telemetry runs entirely in native code, so it survives with no JS alive and across
Doze. A Device Owner app is exempt from background foreground-service-start limits.

## Architecture

- `src/` — owner UI: Supabase auth + `enroll_device` RPC, consent, controls.
- `android/app/src/main/java/com/qwabi/track/`
  - `AdminReceiver` — Device Owner admin component.
  - `QwabiModule` / `QwabiPackage` — the RN bridge (`NativeModules.QwabiTrack`).
  - `ProtectionService` — the always-on reporter + command runner + beacon/relay.
  - `BeaconToken` — HMAC beacon tokens; identical to the DB + Node implementations.
  - `QwabiConfig` — device identity + endpoints store.
  - `QwabiApi` — HTTP client for the dashboard endpoints.
  - `BootReceiver` — restarts protection on boot / update.

The phone talks to the **dashboard** for all telemetry (so it never holds Supabase
keys) and to **Supabase directly** only for owner auth + enrolment.

## Configure

Edit `src/config.ts`:

- `SUPABASE_URL`, `SUPABASE_ANON_KEY` — the ayabonga/supabase project.
- `DASHBOARD_BASE_URL` — the Next.js dashboard (emulator host is `10.0.2.2`).
- `APP_KEY` — must equal the dashboard's `QWABI_APP_KEY`.

## Build & provision (test device)

Device Owner can only be set on a **fresh or just-reset** phone with **no accounts
added**. On a test Samsung:

```bash
cd android && ./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
adb shell dpm set-device-owner com.qwabi.track/.AdminReceiver
```

Then open the app, sign in, and enrol. For production, provision via QR at the
Android welcome screen instead of `adb`.

## Test

```bash
npm test            # JS unit tests
cd android && ./gradlew :app:testDebugUnitTest   # Kotlin unit tests incl. beacon vector
```

## Notes / limits

- Factory Reset Protection accounts are interpreted by the device's FRP agent
  (Google-account ids on Google devices); `applyFactoryResetProtection([])` enables
  FRP without re-binding accounts. Full account binding is OEM-specific.
- `QwabiConfig` uses plain `SharedPreferences`; a production build should wrap it in
  `EncryptedSharedPreferences`.
