# OPX Damm

**OPX Damm** is a native Android app that runs a local security testing engine on your phone. No Docker. No PostgreSQL. No PC needed.

The engine is the ARTEX Go backend with a SQLite database. The app wraps it in a WebView and a foreground service. The engine listens only on `127.0.0.1:8787`.

## Download

Go to [Releases](https://github.com/OPX-Aminul/OPX-Damm/releases) and download the newest `opx-damm-*.apk`.

## Install and update

1. If the old **ARTEX** app (package `com.opx.artex`) is installed, uninstall it once. OPX Damm has a new package name and a new signing key.
2. Install the newest `opx-damm-*.apk`.
3. For later versions, just install the new APK over the app. Every build uses the same committed release key, so you do not need to uninstall again.

On first start the app extracts the bundled skills and starts the engine. The screen shows each step, the progress, and the live engine log.

No login is needed. The app has no setup token, no password and no sign-in screen. It opens the main UI directly (`ARTEX_NO_AUTH=1`).

## Log file and data

- The engine log is saved to **`Download/OPX Damm/artex.log`** in your phone storage. Open any file manager and go to **Downloads → OPX Damm → artex.log**. No storage permission is needed.
- The database (`opx-damm.db`), keys, skills and data stay in the app's private storage. Uninstalling the app deletes them.
- If the engine fails, the error and the last log lines stay on the app screen. Press **Retry** after fixing the issue.

## Permissions

The app asks for **no runtime permission**. It requests no storage, location, camera or notification permission.

Only normal install-time permissions are declared:

- `INTERNET` – the engine opens connections to targets and LLM APIs.
- `FOREGROUND_SERVICE` / `FOREGROUND_SERVICE_SPECIAL_USE` – keeps the local engine running while you use the app.
- `WAKE_LOCK` – keeps the engine alive with the screen off.

## What is in this repository

Only files needed to build and run OPX Damm:

- `cmd/artex` and the Go packages it imports – the engine with SQLite compatibility layer.
- `web` – the web UI, built as a static export and embedded into the engine.
- `skills` – bundled skills, extracted into app storage on first start.
- `android` – Kotlin app shell, icon, manifest and the fixed release key (`opx-release.p12`).
- `.github/workflows/android-release.yml` – builds the web UI, the arm64 engine and the signed APK, then publishes a GitHub Release.

## Build from source

```bash
cd web && npm ci && npm run build:static && cd ..
mkdir -p server/webui/dist && cp -a web/out/. server/webui/dist/
mkdir -p android/app/src/main/jniLibs/arm64-v8a
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -tags embedui -trimpath \
  -o android/app/src/main/jniLibs/arm64-v8a/libartex.so ./cmd/artex
cp -r skills android/app/src/main/assets/skills
cd android && gradle assembleRelease
```

The APK is written to `android/app/build/outputs/apk/release/app-release.apk`.

## How the engine runs on Android

- The engine binary is packaged as `jniLibs/arm64-v8a/libartex.so` and executed directly from `nativeLibraryDir`. Android 10+ forbids executing files from the app's writable home directory, so the app never copies the binary there.
- The engine uses SQLite (`ARTEX_DB=sqlite`), so there is no database server.
- The app passes the active network's DNS servers and the Android system CA bundle to the engine, so HTTPS requests to LLM APIs work from the static Go binary.
- Agent commands run through Android's `/system/bin/sh`. Only tools that exist on the phone are available.

## Credits

Engine based on ARTEX (see `LICENSE`). Android package and engine changes for OPX Damm.
