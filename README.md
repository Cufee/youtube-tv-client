# Scanline TV

An independent YouTube client for Apple TV and Mac. Browse without an account or sign in for subscriptions, playlists, ratings and watch history. Hold Select on a video to open its details. Press Back to return to the navigation rail. The Mac app fills the display and looks and works like the Apple TV app. Use the arrow keys, Return for Select, Escape for Back, Space for Play/Pause and the Menu key to hold Select, or a game controller. Back at the start of Home quits it.

| Playback | Settings |
| --- | --- |
| ![Paused timeline with generated video](Docs/playback.jpg) | ![Playback, content and remote settings](Docs/settings.jpg) |

Captured in the tvOS simulator with the [local fixtures](#test-with-generated-media).

## Run from a clean checkout

Use Xcode 27.2 with a tvOS 27 simulator, or macOS 26 or later for the Mac target. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (tested with 2.49.0). Select the full Xcode toolchain, then run:

```sh
git clone https://github.com/Cufee/youtube-tv-client.git
cd youtube-tv-client
xcodegen generate
open YouTubeTV.xcodeproj
```

Select **YouTubeTV** and a tvOS simulator, or **YouTubeTVMac** and My Mac, then press ⌘R. No local configuration, API key, server or account is required. SwiftPM downloads several gigabytes on the first build. Keep the generated project's `Package.resolved` under version control. Change targets in [project.yml](project.yml) and regenerate instead of editing the Xcode project.

For a physical device, copy `Local.xcconfig.example` to `Local.xcconfig`, set `DEVELOPMENT_TEAM` and a unique `TV_BUNDLE_ID` or `MAC_BUNDLE_ID`, and select your device. The [defaults](Defaults.xcconfig) include this optional, ignored file. An automated app build can instead supply `CODE_SIGN_STYLE=Automatic`, `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` to `xcodebuild`. Keep your team, bundle ID and signing identity stable for updates and Keychain access. The Mac app keeps sign-ins and the phone link in private files under `~/Library/Application Support/<bundle id>`, so sign in and link your phone again after updating from a build that used Keychain. Keep certificates, keys and account credentials outside the checkout. Build settings and Info.plist values are **not secret storage**.

Mac launcher integration is optional. Set `LAUNCHER_FEED_PATH` to a trusted directory to write a local JSON feed with titles, artwork, progress and watch links. The app posts the Darwin notification `<bundle id>.ready` once it fills the display and quits on `<bundle id>.quit`. Both apps open `youtubetv://watch?v=VIDEO_ID&t=SECONDS`.

On Apple TV, **Settings → HDR → Auto** follows the active display output before playback. An HDR-capable TV set to SDR stays on SDR. You can also change this preference in the player when a video offers HDR. An explicit On or Off choice survives updates.

Videos play at a similar volume, −20 LUFS. Each gets one gain for all of it. On Mac, a limiter holds the few peaks that would pass −1 dBTP. On Apple TV, a quiet video is raised only until its highest peak reaches −1 dBTP. **Settings → Playback & Remote → Level Volume** turns this off.

On Mac, the player's audio options have **Level Voices**. It makes the people in a video about equally loud and applies to every video of that channel.

If you linked a phone before YouTube began requiring a screen secret, **link it again once**. Open **Settings → Phone as Remote → Get a Pairing Code** on the TV. In the YouTube phone app, open **Settings → Watch on TV → Link with TV code** and enter the code. The app saves the new screen identity for future connections. This does not change your signed-in account.

On Mac, local resume positions now belong to each bundle ID. Older builds used a shared cache with no owner information. This version leaves that file untouched and starts a new local history rather than importing another installation’s viewing data. Apple TV updates retain the existing store.

## Test with generated media

For repeatable tests, use Python 3.10+ and FFmpeg with lavfi, libx264, AAC, MJPEG, WebVTT and HLS on your PATH. The HDR test also needs libvpx-vp9 with 10-bit support. Start the loopback server, wait for its ready message, and leave it running:

```sh
python3 Scripts/youtube_fixture_server.py --media-dir .fixtures
```

In another terminal, set `TV_SIM` to a tvOS simulator UDID from `xcrun simctl list devices available`. Run the tests serially because they share the local server:

```sh
xcodebuild -project YouTubeTV.xcodeproj -scheme YouTubeTV \
  -destination "id=$TV_SIM" -parallel-testing-enabled NO test
xcodebuild -project YouTubeTV.xcodeproj -scheme YouTubeTVUITests \
  -destination "id=$TV_SIM" -parallel-testing-enabled NO \
  -only-testing:YouTubeTVUITests/YouTubeTVUITests/testRailReachesEveryPageSignedOut test
```

For a manual tour, add `--fixture-url http://127.0.0.1:44199 --auto-account acct_a` to the scheme's Run arguments. This selects fictional account data and generated video in the same app. Remove the arguments to return to normal use. Tests that explicitly require live services skip by default.

## Network and privacy

The app uses unofficial interfaces that may change or stop working. YouTube and its media hosts receive browsing and playback requests. Google receives partial searches for suggestions. Sign-in and TV pairing are optional. The app caches artwork and resume positions locally and reports watches to YouTube when signed in. Treat caches, screenshots and test logs as private.

SponsorBlock is on by default. It sends a four-character SHA-256 prefix of the video ID to [SponsorBlock](https://sponsor.ajay.app/). You can turn it off in Settings.

### Read local diagnostics after a failure

Release builds keep the last 300 debug events and, separately, the last 50 playback failures in the app’s cache. They survive relaunch, but tvOS can reclaim cache space. The debug file contains UTC times, operations, outcomes, safe numeric codes and random playback attempt IDs. Only the private failure file includes failed YouTube video IDs. Neither file is sent anywhere by the app.

When stream lookup fails, `resolution` records the stage and category. Where available it includes playability, the core error code, HTTP status, whether the selected response used an account or contained HLS, and counts of direct, cipher-only and resolved formats. Missing fields mean unknown. The log excludes account details, server messages and media addresses.

On a paired Mac with Xcode, set `TV_DEVICE` and `TV_BUNDLE_ID` to the device and app identifiers. Copy the debug log without launching the app or attaching a debugger:

```sh
umask 077
file=youtubetv-debug.json
xcrun devicectl device copy from --device "$TV_DEVICE" --domain-type appDataContainer \
  --domain-identifier "$TV_BUNDLE_ID" --source "Library/Caches/$file" --destination "$PWD/$file"
```

To identify a failed video, repeat the copy with `file=youtubetv-failures.json`. Keep this file private. Match `event.attempt` to `attempt` in the debug log. Each retry gets a new attempt ID. Use `https://www.youtube.com/watch?v=VIDEO_ID` with the record’s `videoID`. `resolve` means stream lookup, `selectFormat` means picture selection, `load` means before the first frame, and `playback` means after it.

## License and dependencies

[MIT](LICENSE) covers this project's original code, generated icons and test fixtures. The icons can be regenerated with `swift Scripts/render_brand_assets.swift`. No third-party binaries, account implementation, recordings or YouTube artwork are redistributed in the source tree.

| Dependency | Upstream terms |
| --- | --- |
| [TVUIKit and TVPlayerKit f7797dc](https://github.com/Cufee/tv-kit/tree/f7797dc6bb1504641a89999722a481441bff7b88) | [MIT](https://github.com/Cufee/tv-kit/blob/f7797dc6bb1504641a89999722a481441bff7b88/LICENSE) |
| [YouTubeTVKit 0.6.14](https://github.com/Cufee/youtube-tv-apple/tree/v0.6.14) | [MIT](https://github.com/Cufee/youtube-tv-apple/blob/v0.6.14/LICENSE). Its manifest fetches the checksum-pinned [YouTubeTVCore 0.10.7](https://github.com/Cufee/youtube-tv-core/releases/tag/v0.10.7) under [its own terms](https://github.com/Cufee/youtube-tv-core/blob/v0.10.7/LICENSE). |
| [MPVKit 1.1.0-n9.0.2](https://github.com/mpvkit/MPVKit/tree/1.1.0-n9.0.2) | The `MPVKit` product uses [LGPLv3 builds](https://github.com/mpvkit/MPVKit/tree/1.1.0-n9.0.2#license). Its bundled libraries have their own terms. The app does not select `MPVKit-GPL`. |

Before distributing a build, review all upstream notices, source and relinking obligations, platform policies and applicable service terms. The source license grants no rights to third-party media, service data or trademarks. YouTube is a trademark of Google LLC. Google does not sponsor or endorse this project.
