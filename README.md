# remotesim

Watch and drive an iOS Simulator that runs on another Mac, from a terminal on this one, and
install apps on it.

- **`remotesimd`** runs beside the simulator. It streams the simulator's screen and sound, takes
  input for it and installs the apps it is sent.
- **`remotesim`** runs where you sit. It draws the screen in the terminal, plays the sound, sends
  back what you do with the mouse and keyboard, and sends the apps you drop on it.

```
laptop                                         Mac with the simulator
┌─────────────────────────┐   gRPC (TCP)      ┌──────────────────────────────┐
│ remotesim               │ ─ describe ─────▶ │ remotesimd                   │
│  terminal (kitty        │ ─ stream ───────▶ │  idb's libraries             │
│  graphics), speakers    │ ─ input ────────▶ │   screen: framebuffer → HEVC │
│                         │ ─ install ──────▶ │   sound: Core Audio tap →    │
│                         │                   │          Opus                │
│                         │ ◀═ QUIC (UDP) ═══ │   apps: unpack → install     │
└─────────────────────────┘   frames + audio  └──────────────────────────────┘
```

## Using it

On the Mac with the simulator, from a terminal application there (see [Sound](#sound) for why
not over SSH):

```sh
remotesimd                 # the only booted simulator, on port 10900
remotesimd --udid <UDID> --port 10900
```

On your own Mac, in a terminal that supports the kitty graphics protocol over shared memory
(kitty, Ghostty, Rex):

```sh
remotesim --server <host>:10900
```

- The mouse on the picture is a finger on the screen. The wheel or trackpad scrolls. A right
  click is the Home button.
- The buttons drawn beside the picture are the device's: Home, volume, lock. They sit where they
  are on the device's body. The round one above the lock button switches the picture between the
  whole rectangle and the screen's rounded corners.
- What you type is typed on the simulator's hardware keyboard.
- What the simulator plays is heard on your Mac, and not on the simulator's Mac while you watch.
  The simulator's volume buttons change how loud.

`remotesim show --help` lists the options: `--no-control` to only watch, `--no-audio`,
`--chroma 420` for a Mac that cannot decode HEVC 4:4:4, `--fps`, `--scale`, `--bitrate`, and logs
for measuring. `remotesim` alone is `remotesim show`.

## Installing an app

Drop an app on the terminal the picture is in, or name it:

```sh
remotesim install --server <host>:10900 MyApp.app
remotesim install --server <host>:10900 MyApp.app --no-launch   # leave the screen as it is
```

The app is an `.app` bundle built for the simulator, or an archive of one: a zip or a tar, the tar
plain or compressed with gzip or zstd. It is installed on the simulator and brought to the front;
an app that was running is started again. How far the install has got, and how it went, is shown
on the row under the picture, or by the command.

For a script or an agent, `remotesim install` writes its progress to stderr as lines when that is
not a terminal: one when a stage begins and, while the app is sent, one for every tenth of it (or
every two seconds on a slow link). How it went goes to stdout, and the exit status is 0 only if
the app was installed. `--json` makes that one JSON object on one line:

```json
{"bundle_id":"dev.example.myapp","install_ms":386,"installed":true,"launched":true,"launch_ms":24,"name":"MyApp","send_ms":1436,"sent_bytes":419512320,"total_ms":1854,"unpack_ms":1441}
{"error":"There is nothing at /nope/Missing.app","installed":false}
```

Nothing is written on the way: a bundle is read as a tar and sent while it is read, and the
server unpacks it while it arrives, then hands the bundle to the simulator. On a wired link that
is as fast as the link: a 400 MB app took 1.7 seconds over 2.5 Gbit Ethernet, a quarter of a
second of which was the simulator's own install. `remotesim install` prints where the time went.

A terminal types the paths of files dropped on it, so a drop is told from typing by being the
path of an app that is there: as it stands, escaped or quoted for a shell, or as a `file:` URL,
with the terminal's paste marks around it or without. Anything else pasted is typed on the
device as before.

## Building

The client is pure Swift:

```sh
swift build -c release --product remotesim
```

The server drives the simulator through [idb](https://github.com/facebook/idb)'s libraries, which
this package takes as a built libraries package. It needs five changes that are not in idb yet;
they are the `remotesim-essentials` branch of [patskovn/idb](https://github.com/patskovn/idb), on
top of idb's `main`:

1. Read a simulator frame again when the Simulator drew into it meanwhile (torn frames).
2. Push a simulator frame when it is presented, not on a pacer's deadline.
3. Push the frame and the keyframe a full consumer had no room for.
4. Encode HEVC at 4:4:4 when a stream asks for it.
5. Package each C library's headers in a directory of its own.

The first three are fixes to the video stream that this server works without, only worse. The
fourth adds the option the server's code names, and the fifth makes the libraries package usable
from SwiftPM together with idb's unpacking library, which installs need: without either, the
server does not build.

```sh
# In a clone of that branch, on a Mac with Xcode and XcodeGen:
./build.sh build libraries
./build.sh build library-package          # writes Build/LibraryPackage

# Here: point the package at it, under a directory named idb-libraries.
cp -R <idb>/Build/LibraryPackage ./idb-libraries     # or set REMOTESIM_IDB_LIBRARIES to its path
swift build -c release --product remotesimd
```

Without `./idb-libraries` or `REMOTESIM_IDB_LIBRARIES`, the package holds the client alone, so
the client builds on a Mac that has neither idb nor Xcode's simulators.

## Sound

`remotesimd` reads what the simulator's own processes play, with a Core Audio process tap, so
nothing else that plays on that Mac is sent, and another simulator's sound is neither sent nor
muted.

macOS lets a process do that only if the application responsible for it is allowed to record
system audio: System Settings > Privacy & Security > Screen & System Audio Recording > System
Audio Recording Only. For `remotesimd` started from a terminal that application is the terminal.
One started over SSH has no application that can be allowed, and streams the picture without
sound; the client then shows why under the picture.

`remotesimd` checks the permission and never asks for it. A process that taps audio without a
decided permission makes macOS ask, and holds the audio call until someone answers. On a Mac
whose screen was locked, that left its audio service answering nothing, so that nothing on that
Mac played, until the question timed out minutes later.

## Layout

| Path | What |
|---|---|
| `Proto/remotesim.proto` | The four calls a client makes: `Describe`, `Stream`, `Input`, `Install`. |
| `Sources/RemoteSimProtocol` | Swift generated from it (`Scripts/generate-proto.sh`), checked in. |
| `Sources/RemoteSimWire` | The bytes of the QUIC session that carries frames and audio, for both ends. |
| `Sources/RemoteSimServer` | The server: the gRPC service, the QUIC session, audio capture, the device's body, installs. |
| `Sources/remotesimd` | The server's executable. |
| `Sources/remotesim` | The client: terminal drawing, input, audio playback, sending apps. |
| `Sources/RemoteSimShm` | `shm_open` for the client, which Swift cannot call. |

## Tests

```sh
swift test                                  # wire format and client, anywhere
REMOTESIM_IDB_LIBRARIES=<path> swift test   # the server's too, on a Mac with the libraries
```

## How the stream travels

A client asks for a stream over gRPC and is answered with a UDP port, a one-time token and the
fingerprint of a certificate made for that stream. It connects there over QUIC and presents the
token. Each video frame then arrives on a QUIC stream of its own, so a frame held up by a lost
packet does not hold up the ones after it; the client acknowledges frames, and frames not yet
acknowledged are how the server knows to drop frames before encoding them when the network is
behind. There are no periodic keyframes: the client asks for one when it connects and when it
has lost a frame. Sound is Opus on one more QUIC stream, sent only while there is sound.
`Sources/RemoteSimWire/SessionWire.swift` has the bytes.
