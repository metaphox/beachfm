# Handoff: Beach FM to HomePod stereo pair

## Purpose

"Hey Siri, turn on Beach FM" should play Shonan Beach FM (湘南ビーチFM 78.9) on Tao's HomePod **stereo pair** over AirPlay, from an always-on machine, so the iPhone's audio is not used. Mac version now; it moves to a Raspberry Pi (already ordered) later.

## Current state (2026-12-11)

The **standalone menu-bar app** (`app/`, installed as `~/Applications/Beach FM.app`) is the active sender on Tao's Mac, and Tao confirmed it works. The Python/Music agent is no longer loaded: its LaunchAgent was booted out and its plist removed. Both use port 8789, so only one can run.

## Design and why

- **App: `app/BeachFM.swift`** (one file, AppKit, no Xcode project). AVPlayer plays the stream; `AVRoutePickerView` in the panel sends it over AirPlay 2 to the speaker Tao picks (the stereo pair is one entry there). Same HTTP control as the agent on 127.0.0.1:`port`: `POST /start` (waits up to 45 s for audio, then `on` or 500), `POST /stop`, `GET /status` (true/false), `GET /state` (JSON: state, on, url, error, airplay). It disables idle sleep while on (`ProcessInfo.beginActivity`), restarts the stream after two failed watchdog checks, buffers 10 s ahead (`preferredForwardBufferDuration`), and falls back to TuneIn if `stream_url` fails. It reads `stream_url`, `tunein_id`, `port` and `watchdog_interval` from `~/.beachfm/config.json`; `speakers` and `volume` are ignored. "Open at login" uses `SMAppService.mainApp`. Logs go to the unified log through `NSLog` ("Beach FM: ...").
- **Panel UI:** 300 pt wide: title, status dot (green playing, orange connecting, grey off, red error), speaker card with the AirPlay picker, Play/Stop, Open at login, Quit, control-port note. If the port is taken, the note says Siri control is off.
- **Why the speaker is picked by hand:** macOS has no public API to list or select AirPlay routes in code. Private routes were probed and fail for third-party apps: `AVOutputDeviceDiscoverySession`, `AVOutputContext` and AVKit's `AVOutputDeviceDiscoverySessionController` all return empty device lists, even from a signed app bundle. The picker's menu is drawn by a system view service (`AVRoutePickerRemoteViewController`), so device names never reach the app. CoreAudio shows no AirPlay device either. So a "Scan" list in the app's own UI is not possible; the pick lasts until the app quits.
- **Fallback: Music agent `mac/beachfm-agent.py`** (Python stdlib, LaunchAgent `jp.beachfm.agent`, scripts Music.app). It needs no manual speaker pick, since `speakers` in config is selected by AppleScript, but it depends on Music. Endpoints match the app, plus `GET /devices`. AppleScript gotchas found: `st` is a reserved word (ordinal suffix), and reading `current AirPlay devices` returns nothing on this macOS. The agent reads `every AirPlay device whose selected is true` instead; setting `current AirPlay devices` works.
- **Siri: Homebridge + homebridge-script2.** An on/off switch "Beach FM" whose commands are `curl` calls to 127.0.0.1:8789 (JSON printed by `mac/install-mac.sh`; curl `-m 120`, `command_timeout` 125000). It works the same with the app or the agent.
- **Stream:** `https://shonanbeachfm.out.airtime.pro/shonanbeachfm_c` (AAC, about 190 kbps); `..._b` is about 126 kbps. TuneIn lookup: `https://opml.radiotime.com/Tune.ashx?id=s8138&render=json&formats=mp3,aac`.
- **Pi plan:** OwnTone (open-source AirPlay 2 sender). Selecting both HomePods of a pair gives real stereo (owntone/owntone-server issue #1413). A small Pi agent with the same HTTP endpoints drives OwnTone's JSON API, so the Homebridge switch stays the same.

## Progress

1. pyatv version dropped (AirPlay 1 only, no stereo pair).
2. Music agent written. The first Mac test failed with a 500 from `/start`: the AppleScript didn't compile (`st`) and selected speakers read as empty. Both are fixed; the agent played on the pair and an already-playing start was a no-op.
3. Standalone app written. Tested: all HTTP endpoints, idempotent start, TuneIn fallback with a broken `stream_url`, and a busy-port message. Tao confirmed playback to the pair and control work.
4. Panel redesigned (card layout, padding, wrapping); rendered and checked in light and dark mode.

## Open questions

- Does the picked route survive long idle periods (stopped for hours, then started by Siri), or does AirPlay fall back to the Mac speakers? `GET /state` shows `airplay`, but that flag stayed false while playing locally in tests; it is not yet known to be reliable for AirPlay audio.
- After a reboot or app relaunch, the first start plays on the Mac speakers until the pair is picked again. If that turns out to matter in practice, the Music agent is the unattended alternative on the Mac.
- Stereo and dropouts over long listening have not been checked explicitly with the app.

## Next steps

1. Use the app for a few days: check stereo, dropouts, and Siri start after hours idle.
2. Turn on "Open at login" if the app should survive reboots (the speaker still needs one pick after login).
3. When the Pi arrives: OwnTone version with the same HTTP endpoints.

## Files

- `README.md`: setup guide (Music agent, Homebridge, standalone app, Pi plan).
- `app/BeachFM.swift`: the menu-bar app.
- `app/Info.plist`: bundle info (`jp.beachfm.app`, menu-bar only).
- `app/build.sh`: builds `app/build/Beach FM.app` with `swiftc`, signs it ad hoc and installs it into `~/Applications`.
- `mac/beachfm-agent.py`, `mac/install-mac.sh`, `mac/config.example.json`: Music agent, its installer and config template.
