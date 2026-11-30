# Friday's voice loudness and the Mac's volume

How Friday stays audible without surprising anyone, what macOS allows, and what was verified on this Mac
(MacBook Pro M2 Max, built-in speakers, macOS 27.2.1, 30 November 2026).

## What macOS allows

* **No per-application volume above the system's.** An app's own gain (`AVAudioPlayerNode.volume`, the mixer) can only
  attenuate. At a master volume of 0 % (or muted) no amount of in-app gain is heard. There is no supported API to give
  one app more volume than the device's.
* **The device's main volume is settable** through Core Audio (`kAudioHardwareServiceDeviceProperty_VirtualMainVolume`,
  the same control as the menu-bar slider) for devices that expose it: built-in speakers and headphone jack, USB and
  Thunderbolt interfaces, most Bluetooth headphones including AirPods. HDMI/DisplayPort to a TV and AirPlay usually do not.
* **Ducking other apps** is not available system-wide to a third-party app (voice-processing I/O ducks others only while
  the app captures with voice processing, which changes the capture format the wake-word engine was trained on). Music and
  Spotify, however, expose their *own* volume to AppleScript.

So Friday uses three layers, from the least to the most intrusive.

## 1. Friday's own level (always on)

`SpeechLoudness` (Sources/FridaySpeech/SpeechLoudness.swift) processes every chunk before it is played:

| | |
|---|---|
| Level | the RMS of the voiced samples is brought to −17 dBFS (±6 dB with the "Friday's loudness" slider), decided on the first audio of a reply and then only gliding, so phrases from different voices (online, Piper, Kokoro, Apple) come out at one level and nothing pumps |
| Peaks | a smooth limiter (2 ms attack with a look-ahead, 40 ms release) keeps every sample under −1 dBFS: no clipping, no distortion |
| Edges | 4 ms fade-in at the start of each phrase; a 6 ms ramp to zero when a phrase ends away from zero: no clicks between phrases or engines |

Tests (`SpeechLoudnessTests`): a tone 22 dB quieter and one at −4 dBFS come out within 1.5 dB of each other; a full-scale
spike never exceeds the ceiling; phrase edges start and end at < 0.01; silence stays silent.

## 2. Music and Spotify are lowered, not paused (on by default)

`MediaDucker` (Sources/FridaySpeech/MediaDucker.swift): when a voice session opens and while Friday speaks, a player that
is *playing* is brought to 30 % of its own volume and put back afterwards — unless the user changed it in the meantime
(then their value stays). Only players Friday may already automate are touched: the permission is checked with
`AEDeterminePermissionToAutomateTarget(…, askUserIfNeeded: false)`, so ducking never opens a permission dialog in the
middle of a sentence. Nothing is paused, nothing is skipped. (On this Mac, Music automation is authorised; Spotify is not
installed.)

## 3. The Mac's volume, temporarily — only with consent (off by default)

Settings ▸ Voice ▸ Loudness ▸ "Raise the Mac's volume while Friday speaks if it is too low to hear".
`OutputVolumeGuard` (Sources/FridaySpeech/OutputVolume.swift):

1. **Before the first sample** of a reply it reads the default output device: its kind, volume and mute.
2. If the volume is below the **speech floor for that kind of device**, it first writes the original state to
   `~/Library/Application Support/Friday/volume-restore.json`, then raises the volume to the floor. No record, no change.
3. A Core Audio listener watches the volume while it is raised: a change that is not Friday's (the volume keys) is the
   user's decision and is **never overwritten**.
4. After the last phrase (450 ms later, which covers Bluetooth output latency and keeps back-to-back phrases from bouncing
   the volume) it restores the original volume and mute **on the original device**, even if the default output changed
   meanwhile; if that device is gone, or someone changed its volume, it is left alone.
5. If Friday quits mid-sentence, the quit path restores synchronously; after a crash or a force-quit, the next launch
   finds the record and restores the device if it is still at the volume Friday set.

| Output | Speech floor | Never above | Notes |
|---|---:|---:|---|
| Built-in speakers | 40 % | 65 % | |
| External (USB, Thunderbolt, HDMI with volume) | 35 % | 55 % | |
| Wired headphones (headphone jack) | 22 % | 35 % | detected by the jack's data source (`hdpn`) |
| Bluetooth (AirPods and others) | 25 % | 38 % | |
| AirPlay, virtual, aggregate devices | — | — | never changed |

The floor is scaled by the "Friday's loudness" preference (0.5–1.5×) but never exceeds the ceiling, so headphones can never
get a surprise. **Mute**: a mute with the slider up is the user's explicit mute key and is respected (Friday's reply is
still shown on screen) unless "Even when the output is muted" is also on; a slider at 0 % is what the user asked Friday to
speak through. When unmuting, the volume is set to the floor or the user's own level, whichever is lower than the ceiling
— a muted 80 % on headphones comes back at 38 %, not 80 %.

### What raising the system volume also does

It raises everything that is playing, not only Friday. With music playing, layer 2 lowers Music/Spotify at the same time,
so the music stays roughly where it was while Friday is clearly heard. Other apps (a video in a browser) do get louder for
the length of the reply; that is the platform limit, and the reason this layer is off unless the user turns it on.

## Verification

Unit tests against a fake output (`OutputVolumeGuardTests`, every case runs in CI):

| Scenario | Result |
|---|---|
| Built-in speakers starting at 0 %, 5 %, 20 % | raised to 40 % while speaking, back to the starting value after |
| … starting at 50 %, 100 % | not touched (already loud enough) |
| Consent off (the default) | nothing changes, decision "not allowed" |
| Wired headphones, Bluetooth at 0 % with preference 1.5× | ≤ 35 % / ≤ 38 % (ceilings), below the speakers' level |
| AirPlay, virtual outputs | never changed |
| Muted with the slider at 60 % | mute respected; with "even when muted": unmuted at ≤ 65 %, restored to muted 60 % |
| User changes the volume during the reply | their value is kept |
| Two replies 200 ms apart | raised once, restored once (no bounce) |
| Bluetooth device disappears mid-reply | not touched again |
| Crash mid-reply, next launch | restored if untouched; left alone if the user changed it before the relaunch |

On this Mac's real built-in speakers through Core Audio (`FRIDAY_VOLUME_HW_TEST=1 swift test --filter
OutputVolumeHardwareTests`, opt-in because it changes the volume; nothing is played): starting at 0, 5 and 20 % → raised to
0.40 and restored within 0.02; a volume set from outside while raised was seen by the real Core Audio listener and kept
(0.30); a crash record restored the real device. The original 25 % was restored at the end of the run.

### Not verified on hardware here

AirPods, other Bluetooth headphones and external speakers were not connected to this Mac during the work: their device
classification (`kAudioDeviceTransportTypeBluetooth/BluetoothLE`, USB, HDMI) and their floors/ceilings are covered by the
unit tests only. Disconnecting Bluetooth during speech is covered by the fake device ("device disappears"); the player
side of that case (`SpeechPlayer` reconnecting to the new output) was already tested in `SpeechPlayerTests`.
