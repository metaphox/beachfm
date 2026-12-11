# Beach FM to a HomePod stereo pair (Mac now, Raspberry Pi later)

"Hey Siri, turn on Beach FM" makes the Mac play Shonan Beach FM on the HomePod stereo pair over AirPlay 2. The iPhone is not involved.

```
Siri / Home app
  -> Homebridge switch "Beach FM"  (homebridge-script2)
  -> curl http://127.0.0.1:8789/start
  -> beachfm agent (LaunchAgent, in your login session)
  -> Music app: AirPlay to the stereo pair, opens the Beach FM stream
```

The Music app sends the audio, because macOS's own AirPlay 2 is the only sender on a Mac that treats a stereo pair as one speaker with left and right channels. The agent only tells Music what to do (AppleScript), keeps the Mac awake while it plays, and restarts the stream if it drops. It uses Apple's built-in python3, with no extra packages.

## Mac setup

### 1. Install the agent

Copy the `beachfm-streamer` folder to the Mac, then:

```bash
cd beachfm-streamer/mac
bash install-mac.sh
```

It installs into `~/.beachfm`, starts the agent at login (LaunchAgent `jp.beachfm.agent`), and lists the AirPlay speakers Music can see. macOS may ask whether python3 may control Music: click OK.

Put the stereo pair's name from that list into `~/.beachfm/config.json`:

```json
{ "speakers": ["Living Room"], "volume": 35 }
```

`speakers` can hold several names for multi-room. No restart is needed after editing.

### 2. Test

```bash
curl -X POST http://127.0.0.1:8789/start    # takes a few seconds; answers "on"
curl http://127.0.0.1:8789/status           # true
curl -X POST http://127.0.0.1:8789/stop
```

Log: `~/.beachfm/agent.log`.

### 3. Siri through Homebridge

```bash
brew install node
sudo npm install -g --unsafe-perm homebridge homebridge-config-ui-x
sudo hb-service install --user "$(whoami)"
```

Open http://localhost:8581, add the bridge to the Home app with its QR code, install the plugin **homebridge-script2**, and paste the JSON that `install-mac.sh` printed as a platform entry in Config. Restart Homebridge. A "Beach FM" switch appears in the Home app: "Hey Siri, turn on Beach FM" / "turn off Beach FM". It works in scenes and automations too.

Homebridge runs as a background service outside your login session, so it cannot script Music itself. That is why it calls the agent over HTTP on 127.0.0.1.

### Mac requirements and behavior

- You must stay logged in (the screen can be locked). The agent prevents idle sleep while it plays; a closed MacBook lid without an external display still sleeps.
- Music shows Beach FM as playing. If you start something else in Music, the agent sees that and treats Beach FM as switched off.
- `"volume"` sets each speaker's AirPlay volume at start; `null` leaves it alone.
- If the configured stream address fails, the agent asks TuneIn (station s8138) for the current one.

The earlier pyatv version is gone: pyatv speaks AirPlay 1 and cannot play to a stereo pair. If you ran its installer, you can delete `~/.beachfm/venv` and `~/.beachfm/beachfm`.

## Standalone Mac app (no Music app)

`app/` is a menu-bar app that plays the stream itself (AVPlayer) and sends it over AirPlay 2. Build and install it into `~/Applications` (Command Line Tools are enough):

```bash
bash app/build.sh
```

Click the radio icon in the menu bar. The panel has the AirPlay picker (choose the stereo pair), Play/Stop and "Open at login". The app serves the same `/start`, `/stop`, `/status` and `/state` endpoints on the `port` from `~/.beachfm/config.json`, so the Homebridge switch works unchanged. Run either the app or the Python agent, not both. To switch to the app, unload the agent: `launchctl bootout gui/$(id -u)/jp.beachfm.agent`.

Limits: macOS has no public API for picking an AirPlay speaker in code, so you choose the pair once in the picker after each launch of the app. Stop and start reuse the same player, so the choice should hold while the app runs. `speakers`, `volume` and `/devices` are Music-agent features only; set volume on the HomePods. The app buffers 10 s ahead to ride out network dips.

## Raspberry Pi plan

The Pi has no Music app, so it uses **OwnTone** (open-source AirPlay 2 sender, runs on Raspberry Pi OS):

- OwnTone lists the two HomePods of a pair separately. Selecting both plays proper stereo, with each HomePod keeping its left/right role. Users confirmed this in OwnTone issue #1413; showing the pair under one name is still open there.
- Beach FM is added to OwnTone as a radio station (a `.m3u` file with the stream URL in its library folder).
- OwnTone has a JSON API, so a small Pi version of the agent turns on the two outputs, starts the station and stops it. The Homebridge switch stays the same (same `curl` commands), and Homebridge moves to the Pi.

That version gets written when the Pi arrives.
