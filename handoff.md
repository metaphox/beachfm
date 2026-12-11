# Handoff: Beach FM to HomePod stereo pair

## Purpose

"Hey Siri, turn on Beach FM" should play Shonan Beach FM (湘南ビーチFM 78.9) on Tao's HomePod **stereo pair** over AirPlay, from an always-on machine, so the iPhone's audio is not used. Mac version now; it moves to a Raspberry Pi (already ordered) later.

## Design and why

- **Sender: the Music app.** A HomePod stereo pair needs AirPlay 2. pyatv (the first version) only speaks AirPlay 1 (RAOP) and cannot play to a stereo pair, so it was dropped. On macOS the only scriptable AirPlay 2 sender that treats a pair as one speaker is Music.app (AppleScript: `set current AirPlay devices to {...}`, `open location <url>`).
- **Agent: `mac/beachfm-agent.py`.** Python standard library only, run by Apple's `/usr/bin/python3`. Runs as LaunchAgent `jp.beachfm.agent` in the login session (a LaunchDaemon cannot send Apple Events to Music). HTTP on 127.0.0.1:8789: `POST /start`, `POST /stop`, `GET /status` (true/false), `GET /state` (raw Music state as JSON), `GET /devices`. Same actions on the CLI: `beachfm-agent.py start|stop|status|state|devices|serve`. It runs `caffeinate -i` while on and has a watchdog that restarts the stream if it stays down.
- **Siri: Homebridge + homebridge-script2.** An on/off switch "Beach FM" whose commands are `curl` calls to the agent (`install-mac.sh` prints the JSON). Homebridge runs as a service outside the login session, which is why it calls the agent over HTTP instead of scripting Music itself.
- **Config:** `~/.beachfm/config.json`: `speakers` (Music's AirPlay names; a stereo pair is one name), `volume` (0-100 or null), `stream_url`, `tunein_id`, `port`, `watchdog_interval`.
- **Stream:** `https://shonanbeachfm.out.airtime.pro/shonanbeachfm_c` (AAC, about 190 kbps); `..._b` is about 126 kbps. Found through TuneIn (`https://opml.radiotime.com/Tune.ashx?id=s8138&render=json&formats=mp3,aac`). The agent falls back to that TuneIn lookup if the configured URL fails.
- **Pi plan:** OwnTone (open-source AirPlay 2 sender). Selecting both HomePods of a pair gives real stereo (reported in owntone/owntone-server issue #1413); the pair is not shown as one name there. A small Pi agent with the same HTTP endpoints would drive OwnTone's JSON API, so the Homebridge switch config stays the same.

## Progress

1. pyatv version written, then dropped (no stereo pair support).
2. Music.app agent and `install-mac.sh` written. Tested in a cloud VM only with Music mocked.
3. First real test on this Mac (2026-12-11): `curl -X POST http://127.0.0.1:8789/start` answered `https://shonanbeachfm.out.airtime.pro/shonanbeachfm_b did not start`, and playback was sometimes mono.
4. Fix (latest zip, the version with `music_state()` in the agent):
   - Status now reads Music's actual state (player state, current track class, `current stream URL`, selected AirPlay devices) in one AppleScript call. The old check relied only on `current stream URL` and apparently failed even while playing.
   - Speakers are selected first, then a 3 s wait before `open location`, so playback does not start on one HomePod of the pair.
   - Start waits up to 45 s per stream URL for buffering.
   - Start does nothing if the stream is already playing on the right speakers.
   - If start fails, the switch goes back to off (before, the watchdog kept re-opening the stream every 20 s, which re-joined the pair and is the likely cause of the mono moments).
   - The watchdog restarts only after two failed checks in a row.
   - Homebridge timeouts raised: curl `-m 120`, `command_timeout` 125000.

5. Mac test passed with the Music agent after two AppleScript fixes (reserved word `st`; selected speakers read via `whose selected is true`).
6. Standalone menu-bar app in `app/` (AVPlayer + AVRoutePickerView, same HTTP endpoints). Private AirPlay routing APIs (`AVOutputContext`, `AVOutputDeviceDiscoverySession`) return no devices without Apple entitlements, so the speaker is chosen in the picker after each launch. HTTP control and the TuneIn fallback were tested; playback to the HomePod pair through the picker has not been tested yet.

## Open questions

- Is the fix working? Not yet tested on the Mac.
- What does Music report while the stream plays? Run `curl http://127.0.0.1:8789/state` during playback. Check that `kind` is "URL track" or `stream` is non-empty, and that `speakers` matches config.
- The kind of mono: one HomePod silent, or both HomePods playing the same channel.
- Music's AirPlay 2 buffer cannot be lengthened by script. Tao is fine with about 10 s of delay; if dropouts continue, an alternative is a local re-streamer (for example ffmpeg relaying to a local HTTP stream with a larger buffer) that Music opens instead of the remote URL.

## Next steps

1. `cd mac && bash install-mac.sh` (reinstalls the agent and reloads the LaunchAgent). Approve "python3 wants to control Music" if asked.
2. Put the pair's name from the printed device list into `~/.beachfm/config.json` under `speakers`.
3. `curl -X POST http://127.0.0.1:8789/start`, then `curl http://127.0.0.1:8789/state` and `tail -50 ~/.beachfm/agent.log`. Fix whatever the state and log show.
4. Listen for mono or dropouts over a few minutes.
5. Set up Homebridge and homebridge-script2 (README section 3), and test "Hey Siri, turn on Beach FM".
6. When the Pi arrives: OwnTone version with the same HTTP endpoints.

## Files

- `README.md`: setup guide.
- `mac/beachfm-agent.py`: the agent.
- `mac/install-mac.sh`: installer (copies to `~/.beachfm`, LaunchAgent, prints the Homebridge JSON).
- `mac/config.example.json`: config template.
