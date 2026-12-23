# fastcord

A fast, native third-party Discord client written from scratch in Jai. No browser, no
webview (but for Discord's captcha, below). Metal on macOS, Direct3D 11 on Windows, OpenGL (EGL) on Linux.

## Goals

- Instant, smooth, low battery: render only when something changes or animates.
- Immediate-mode UI library written here (after Ryan Fleury's UI series).
- Pixel-faithful to the official client's layout, colors and interactions.
- **Indistinguishable on the network**: the `discord` module produces the same traffic as the official
  desktop client doing the same actions: requests, headers and their wire order, TLS ClientHello,
  HTTP/2 and HTTP/3 settings, gateway payloads, telemetry and timing. Install-specific values (ids,
  tokens) differ; what Discord's servers see of the client's health and behaviour does not. Proof:
  `traffic/` (official captures) and `traffic/PARITY.md` (tests and the last live session).

## Layout

| Path | What |
|---|---|
| `build.jai` | The whole build: C libraries, the app, tools, tests, benches, releases. |
| `src/netio` | `Stream` interface (read/write/close) + TCP. Every protocol sits on a `Stream`. |
| `src/tls`, `src/quic` | TLS and QUIC over vendored BoringSSL and ngtcp2, configured like Chrome (the official client is Electron); OS trust store. |
| `src/ostls` | The native updater's TLS: the OS's own library (SecureTransport, SChannel) set up as Rust's native-tls does, and on Linux `src/tls`'s rustls profile. |
| `src/inflate`, `src/zstd`, `src/brotli` | Decoders (Wuffs, zstd, brotli): the gateway uses zstd-stream; HTTP responses may be gzip/br/zstd. |
| `src/crypto` | Hashes, HMAC/HKDF, AEADs, P-256, SLH-DSA, X25519 over BoringSSL; BLAKE3. |
| `src/keys` | Identity keypairs for self-hosted servers: the BLAKE3 Merkle root, durable key files beside `<state>`. |
| `src/serve`, `src/sqlite` | `fastcord -serve:<file> [-port:N] [-backups:<dir>] [-owner:<key>] [-proxy-protocol] [-install \| -uninstall]` (`fastcord -key` prints a key), a self-hosted server: one SQLite file (numbered schema, rolling `VACUUM INTO` backups, a log beside it), TLS 1.3 under a pinned self-signed certificate, ALPN `fc/1`; voice media on UDP at the same port number. Checked by `src/tests/serve.jai` and `src/tests/serve_voice.jai`. How to host one: the site's [Self-hosting](https://creikey.com/fastcord/#self-hosting) section. |
| `src/etf` | Erlang External Term Format codec (gateway uses `encoding=etf`) and JSON. |
| `src/http` | HTTP/1.1, HTTP/2, HTTP/3, WebSocket over vendored picohttpparser, nghttp2, nghttp3, wslay. |
| `src/discord` | Unofficial Discord library: REST, gateway, telemetry, voice, state store. |
| `src/voice*`, `src/opus`, `src/audio` | Voice: RTP, DAVE/MLS end-to-end encryption, Opus, CoreAudio / WASAPI / ALSA. |
| `src/video` | Camera and screen capture and the H.264/H.265 encoder for calls and Go Live (macOS: AVFoundation, ScreenCaptureKit, VideoToolbox; Windows: Media Foundation, DXGI; Linux: V4L2 cameras and openh264, no screen capture yet), and the camera's background blur or picture: MediaPipe's selfie segmenter as one compute kernel on Direct3D 11, OpenGL 4.3 or Metal (`segment.jai`). |
| `src/platform`, `src/gfx` | Window, input, display link, clipboard; the renderers (Metal, D3D11, OpenGL) and text (CoreText, DirectWrite, FreeType + HarfBuzz). `webview*.jai`: the window Discord's captcha opens in, the system's web view (WKWebView, WebView2, WebKitGTK) loaded only then. |
| `src/ui` | Immediate-mode UI core: keyed boxes, layout, animation, text editing. |
| `src/app` | The client itself. |
| `src/tool_capture*`, `src/tool_scrub`, `src/tool_trafficdiff`, `src/discord_parity` | Recording the official client (DevTools protocol), scrubbing captures, diffing traffic, the live session runner. |
| `traffic/` | Committed scrubbed captures of the official client, one per scenario. |
| `tests/` | Scenarios (`scenarios/*.scn`), UI scripts (`ui/`), benches (`bench/`). |
| `tools/` | Dev scripts; `python3 -I tools/commits_live.py` opens a live commits-per-minute graph of `main`. |

## Build and run

Needs Jai (beta 0.2.030 or later, `jai` on `PATH`). Local builds (dev, debug, tests, tools) compile the C
with the machine's own compiler: MSVC on Windows, clang on macOS, `cc`/`c++` on Linux. What ships (`app`,
`release`) and every cross-build for Linux use [cross_cc v2](https://github.com/SamHSmith/cross_cc/releases/tag/v2),
downloaded into `build/cross_cc/v2` on first use and SHA-256 checked before extraction. The complete package
includes its headers and runtime sources. Per OS it also needs:
- macOS: the Xcode command line tools, for clang, the SDK (headers, libc++, frameworks), `libtool` and `lipo`.
  cross_cc's linker cannot read the Xcode 27 SDK; the build then uses the command line tools' SDK if that one
  is older (`MacOSX26.sdk` or earlier).
- Windows: the Visual Studio Build Tools (MSVC, its headers and libraries).
- Linux: a C and C++ compiler (`cc`, `c++`) and `ar` for local builds; `unzip` for the cross_cc package.
  Linux builds are also cross-compiled from Windows or macOS with `cross_cc cc` against glibc 2.17:
  append `linux` to any target, e.g. `jai build.jai - dev linux`
  writes `build/fastcord-dev` for x86_64 Linux.
- Android (early, see `TODO.md`): the Android SDK with the NDK, `platforms;android-34` and build-tools, found
  through `ANDROID_HOME`. `jai build.jai - android` writes `build/android/fastcord-aarch64.apk` for phones,
  `- android x64` `fastcord-x86_64.apk` for the emulator; `debug` builds it unoptimised in about a third of the
  time. It runs on Android 13 and later; install with `adb install -r <apk>`. No Java or
  Gradle: Jai's toolchain writes and signs the APK, with a debug key it makes in `build/android/.build_android`.

```sh
jai build.jai - dev       # build/fastcord-dev: optimised with symbols, for daily use
jai build.jai             # build/fastcord: very optimised
jai build.jai - debug     # build/fastcord-debug: unoptimised, frames take ~5x longer
jai build.jai - dev --notify  # the same, with a desktop notification and sound when it finishes or fails
jai build.jai - help      # every target
./build/fastcord-dev      # logs in with $FASTCORD_TOKEN or <state>/token
```

Every build first compiles the vendored C (`vendor/`) into `build/fc_vendor.a` (BoringSSL takes
about a minute the first time); `jai build.jai - c` does only that.

`<state>` is `~/Library/Application Support/fastcord/state` (macOS), `%LOCALAPPDATA%\fastcord\state`
(Windows), `${XDG_DATA_HOME:-~/.local/share}/fastcord/state` (Linux) or `/data/data/com.creikey.fastcord/files/state`
(Android). With no token (or a rejected one) the app
opens the login page: email or phone number and password (with the multi-factor step), or the QR code
for the mobile app, as the official client does (`src/discord/auth.jai`, `remote_auth.jai`). When Discord answers either with a captcha, it opens in a small
window with the system's web view and the request goes again once solved (`src/app/captcha.jai`;
`./build/fastcord-dev -captcha-test:10000000-ffff-ffff-ffff-000000000001` checks that window end to end
with hCaptcha's test key, which solves itself). The token
it gets is saved there, in `<state>/token`, with up to four more from the account popout's Switch Accounts
(`src/app/accounts.jai`). A small "Log in with a token" link takes a token copied from a browser instead.

## Testing

```sh
jai build.jai - check-full       # overall check, on request (~3 min): test + ui + bench budget + secrets scan
jai build.jai - test [names]     # the offline traffic-parity tests (substrings pick tests)
jai build.jai - ui               # headless UI scripts (tests/ui) and the dead-control sweep
jai build.jai - module <name>    # type-check one module, every procedure
```

Headless app runs render offscreen and write a PNG, driven by a script of input events with assertions
(`click`, `dclick`, `down`/`move`/`up`, `rclick`, `type`, `key enter cmd`, `scroll`, `wait`, `shot`,
`expect_selection`, `expect_clipboard`, `expect_title "<text>"` (the window's title), `never_visible <seconds> "<text>"` (fails on any frame that shows it), `steady <seconds> "<text>"` (fails on any frame that moves it); attachments: `stage <path>...`, `drop <path>...`,
`paste_image <png>`, `paste_files <path>...`, `drag_enter`/`drag_leave`, `wait_attachments`,
`expect_attachments`, `upload_limit <bytes>`, `expect_notice`; read state: `focus out|in`, `incoming <word>`, `acked`; visibility: `window hidden|shown`, `expect_built <n>` (frames that built the UI); REST: `feature_reply <op> <tag> <status> <json>` hands a view a reply as if it came back; the gateway: `gateway down|up`; self-hosting: `serve_join [name]` joins a `-serve` run in the same process (a name starts another), `expect_served` fails on any request it had no route for). The `ui` suite runs a `tests/ui` script on
`chat.jsonl`, or on the `.jsonl` of the same name beside it:

```sh
./build/fastcord-dev -shot:out.png -dpi:1 -fixture:tests/ui/chat.jsonl \
    -channel:1546820603343016006 -script:tests/ui/select_across_messages.txt
./build/fastcord-dev -shot:out.png -dpi:1 -live:12 -channel:<id>   # real network, read-only
```

`FASTCORD_STATS=1` prints the frame rate and what is animating (idle should be ~0 fps), plus per-phase
timings for frames over 25 ms, and on exit the focused field's text. A frame stuck for 5 s writes a hang
report (the lock the UI thread waits on and its holder) to stderr and to `logs/` beside `<state>`. All
mutexes go through `locks`, which panics at the faulty call on misuse instead of deadlocking.

No CI runs tests or checks; GitHub Actions only builds releases (`release.yml`, below), deploys the site and
records the Discord host versions. Jai is private, so the release build
downloads it from `ci/jai-server`, a Fly.io app (`fastcord-jai`) that serves `/data/jai.zip` only to the
`JAI_PASSWORD` repo secret; never put Jai, or a link to it, anywhere public. To rotate the password, set it
with `fly secrets set JAI_PASSWORD=...` and `gh secret set JAI_PASSWORD`. To update Jai, zip it (top folder
`jai/`) and `curl -T jai.zip -H "Authorization: Bearer <UPLOAD_PASSWORD>" https://fastcord-jai.fly.dev/jai.zip`;
the upload password is a separate Fly secret that GitHub never holds.

## Performance

The UI is immediate-mode and rebuilt twice per frame, so its cost is paid every frame. The app sleeps
until input arrives, so what a user feels is latency: input to the GPU finishing the frame, starting
from idle clocks. That is the headline number, not throughput. Measure before and after any UI or
rendering change:

```sh
jai build.jai - bench save       # build dev, run tests/bench/*.txt, keep it as build/bench/baseline.jsonl
jai build.jai - bench            # same, compared with the baseline, budget checked
jai build.jai - bench chat       # one script
python3 -I tools/folded.py build/bench/chat.folded top 30              # hottest procedures
python3 -I tools/folded.py build/bench/chat.folded callees 'message_row' 3
python3 -I tools/folded.py build/bench/chat.folded callers 'box_make_key' 3
```

- `tests/bench/make_bench_fixture.py` writes `build/bench/heavy.jsonl` and generated images in
  `build/bench/media` shaped like a made-up heavy account (users, avatars, guilds and folders,
  channels, roles, emoji, unreads, mutes, read states), plus a 400-message guild channel and a
  300-message DM for the chat benches, and a channel of unmatched-markdown messages (`chat_markdown`). `-shape:<file>` writes a real account's shape for comparison;
  never commit it.
- `FASTCORD_MEDIA_DIR=<dir>` serves CDN images from files named by the URL's last path component, so
  fixture runs load avatars, icons and emoji like a live run, offline.
- `tests/bench/*.txt` are scripts. `bench <name>` starts a measured section, `bench_off` ends it,
  `repeat N <cmd>` repeats a command, `sweep x0 y0 x1 y1 n` moves the mouse in steps, `open <channel id>`
  or `open unread_dm` opens a channel, and `settle <seconds>` runs real-time frames so loads finish.
  `account.txt` runs unchanged on the fixture and live.
- Measured frames run at a real 60 Hz cadence and each waits for the GPU, so CPU and GPU start every
  frame from idle, as in use. Per section the report gives latency, UI pass and render CPU time,
  `ui.Stats` counters, and quads and draw calls.
- Any app run takes `-bench[:<file.jsonl>]`, `-prof:<prefix>` (samples the UI thread at ~1 kHz; writes
  `<prefix>.txt` and `<prefix>.folded` for speedscope.app; self time is exact, callers approximate),
  `-trace:<file>` (a Chrome trace of `prof.zone` scopes) and `-shape:<file>`.
- On a real account, read-only: `./build/fastcord-dev -bench -dpi:1 -live:15 -script:<s> -prof:build/bench/live`.
  Don't type in such a script: typing sends "is typing" from the account.
- `tests/bench/budget.json` caps the deterministic counters (boxes, text layouts, draw commands, draw
  calls) per section; `bench` and `check-full` fail when one grows. Timings are never checked: they vary by machine.
  The exception is `startup.txt` (`bench startup`): from `main()` to READY in the store, to the first frame, and
  to the open channel drawn with all its images, plus resident memory once idle (`startup_report`), each capped
  far above any machine's time so only slow work creeping onto the path to the first frame fails it.

Keep the UI immediate-mode. Make each pass cheaper instead of caching results across frames:
- Declare only what can be seen. `ui.list_window` turns a uniform list into a spacer plus the visible
  rows. `ui.offscreen(box)` tells you a box was outside its clip last frame, so you can skip its children.
- Sort with decorated keys computed once per element, never table lookups inside a comparator.
- Look up a table entry once, by pointer (`table_find_pointer`).
- Per-pass memory comes from the UI arena or `temp` (reset every frame); nothing is freed one by one.

## Conventions

- Idiomatic Jai: Jai's own modules, `temp` only for data that dies before its thread's reset; see
  `src/STYLE.md`.
- Errors are small enums or bools, not strings.
- UI text is English in the source and wrapped where it is shown: `L("Save")`, `Lp("% member",
  "% members", n)` for counts, `%1 %2` where a translation may reorder arguments; dates through
  `date_format` and the language's `LOCALE_FORMATS`. After adding or changing text, run
  `python3 -I tools/i18n.py extract` (rewrites `src/app/lang/keys.txt`) and translate the new keys
  (`tools/i18n.py missing <code>`, `check`); a key not yet in a language shows in English.
- Secrets (tokens, passwords, raw captures) live only in `.secrets/` and `discord_credentials.txt`,
  both gitignored. Never commit them.

## Fingerprint regressions

Where our traffic differs from the official client, and why. Checked against Chrome 152.0.7977.167 (the
official Windows client 1.0.9266, Electron 44): its ClientHello to Discord over TCP equals ours in every
field but the random, GREASE and key share values, ECH GREASE's random payload length and the random
extension order: cipher suites, groups, key shares, ALPN, ALPS, brotli certificate compression, ECH GREASE,
and signature algorithms led by a GREASE value and ML-DSA-44/65/87 (`tls_chrome_hello`). A host still on
Chrome 148 gets 148's hello (`tls.Config.chrome_major`, `quic.connect`), from the same BoringSSL.
QUIC transport parameters (with 152's connection option ORIG; `quic_chrome_transport_params`), ALPN and the
Initial datagrams match exactly: two 1250-byte datagrams with an 8-byte
DCID, empty SCID, no token and a 2-byte Length, packets 1 and 2 numbered with 1 then 2 bytes, and QUICHE's chaos
protection inside (the ClientHello's head and tail in packet 1, its middle in packet 2, CRYPTO frames split
among PINGs and PADDING; `quic_chrome_initials`). HTTP/3 starts as Chrome's does: sorted SETTINGS plus a GREASE
setting and frame, QPACK streams silent until used, each PRIORITY_UPDATE just before its request's HEADERS
(`quic_h3_control_stream`), and replay-safe requests in 0-RTT on resumed sessions. The ngtcp2 and nghttp3
patches that do this are listed in their `vendor/*/README.md`.

Packet numbers come from one counter across the Initial, Handshake and 1-RTT spaces with none skipped, as
QUICHE's do (`QuicPacketCreator::NextSendingPacketNumber`). No known fingerprint gap remains against Chrome.

The official client's native updater (`updater.node`, Rust) is not Chrome: on macOS and Windows its manifest
checks and package downloads are HTTP/1.1 over the OS's TLS with native-tls's settings. fastcord sends them
through `src/ostls` on the same libraries, so the hello is the OS's by construction: on macOS and Windows it
equals the official updater's (0.0.419, 1.0.9266) but for the random (`ostls_client_hello`), and the request
is byte for byte the captured one (`updater_wire`). The Linux updater links rustls 0.23 instead, and fastcord's
hello there (BoringSSL with `vendor/boringssl/patches/0001-rustls-hello.patch`) has every field of 1.0.167's
but the random values, with its extensions in one of the 65536 orders rustls makes (`ostls_client_hello`).
Its ALPN offers h2; over HTTP/2 the requests are framed as hyper's h2 client frames them (`updater_h2_wire`),
which comes from hyper's and h2's sources: the Linux updater's HTTP/2 traffic itself is not captured.

## Releasing

Releases ship when a human asks for one, usually by asking Claude, or when the issue bot on the
maintainer's machine reaches inbox zero (every open issue by creikey, or approved with "Do it", fixed). First run
`python3 -I tools/vendor_check.py`: it lists vendored libraries with a newer upstream release or an OSV.dev
advisory (each `vendor/<lib>/README.md` has an `- Upstream: <repo> <tag or commit>` line); update any with a
security fix. If `src/e2e`, `src/keys` or
`src/fc_text` changed since the last tag, add that release's E2E fixture (`jai build.jai - run src/tests/e2e.jai`,
then `build/e2e make-fixture <version>` writes `tests/data/e2e/<version>`; commit it, never rewrite an old one), so every
later build is checked against what it left on disk. Push `main`, pick the version
after `gh release list -L 1`, and run `.github/workflows/release.yml`:

```sh
gh workflow run release.yml -f version=v0.5.0
gh run watch "$(gh run list -w release.yml -L 1 --json databaseId -q '.[0].databaseId')"
```

It drafts the release (notes from the commit titles since the last tag, `tools/release_notes.py`), builds `release <tag>` on a Mac runner (the Mac app) and a
Windows runner (Windows and Linux), uploads the archives, and publishes the release once all three are in.
The version is the tag; nothing is bumped by hand. `jai build.jai - release v0.5.0` builds the same
archives into `dist/` locally (macOS: `fastcord-macos.zip`; Windows: `fastcord-windows.zip`,
`fastcord-linux-x86_64.tar.gz` and `fastcord-server-linux-x86_64.tar.gz`).

- Windows: `Fastcord.exe` (GUI subsystem, icon from `assets/fastcord.ico`), zipped. Not code-signed, so
  SmartScreen warns on first launch. It then offers to install itself per user (`%LOCALAPPDATA%\Programs\fastcord`,
  a Start menu shortcut, an Apps & Features entry; `platform.install`).
- Linux: one x86_64 binary for every distribution. It links only glibc (2.17+) and opens everything else at
  run time with `dlopen`: libwayland-client and libxkbcommon (native Wayland), else libX11, libEGL for OpenGL 3.3, fontconfig,
  libasound (ALSA, which PipeWire and PulseAudio serve), and when present libdbus (notifications, the tray, the launcher badge), libXss (idle time), libXi (global keybinds) and, only when Discord asks for a captcha, WebKitGTK (`libwebkit2gtk-4.1`, `-4.0` or `libwebkitgtk-6.0`).
  AAC (video soundtracks, .m4a) comes from `libfc_aac.so` beside the binary: FFmpeg's native AAC decoder (LGPL,
  `vendor/ffmpeg`), which build.jai links on its own rather than into the binary so users can swap it; without it
  AAC plays silent. `tools/package_linux.py` packs both with the LGPL text, a desktop entry (the
  `fc://` and `discord://` handler), the icon and `install.sh` (per user in `~/.local`, or system-wide as root; the
  binary and the library go to `lib/fastcord/`, linked from `bin/`). The same binary is
  also the headless server, `fastcord-server-linux-x86_64.tar.gz`, with a systemd unit and a README:
  `-serve` runs before any display library is opened.

The site and the in-app updater both use the latest release:
- download links: `https://github.com/creikey/fastcord/releases/latest/download/fastcord-macos.zip`,
  `fastcord-windows.zip`, `fastcord-linux-x86_64.tar.gz`, `fastcord-server-linux-x86_64.tar.gz` (the
  Self-hosting section shows that button only once the latest release has it)
- the app checks `api.github.com/repos/creikey/fastcord/releases/latest` at launch and every 6 hours;
  when the tag is newer than its own version, an **Update** pill appears in the title bar and opens
  creikey.com/fastcord (right-click it for a menu that explains it and hides it for 3 days). fastcord never
  updates itself: no download, swap or restart of its own binary. Dev builds never check.

Releases are ad-hoc signed and not notarized, so macOS blocks the first launch (users click **Open
Anyway** in System Settings → Privacy & Security). Notarizing needs an Apple Developer ID; sign with
`codesign --sign "Developer ID Application: …" --options runtime` and submit with `xcrun notarytool`
before zipping.

## Website

`site/` is the page served at creikey.com/fastcord. `.github/workflows/pages.yml` deploys it on pushes to
`main` that touch `site/`. `python3 -I tools/parity_viz.py` regenerates `site/parity.json` (the wire
timeline) from `traffic/` and the last live session's scrubbed captures (`.secrets/ours/`); it keeps only
request shapes and timings.

## Licence, trademarks and credits

fastcord's own code is MIT (`LICENSE`); vendored libraries keep their own licences (`vendor/<lib>/README`).

fastcord is an unofficial client. It is not affiliated with, endorsed by or sponsored by Discord Inc.
"Discord" is a trademark of Discord Inc., used here only to say which service fastcord talks to.

The repository ships no Discord artwork. Icons are Phosphor (MIT, `assets/icons/`). Emoji images are
Twemoji (CC-BY 4.0, by Twitter and contributors), and the gg sans font and default avatars are fetched
from Discord's servers at runtime, as the official client does.
