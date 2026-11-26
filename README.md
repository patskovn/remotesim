# remotesim

Watch and drive an iOS Simulator that runs on another Mac, from a terminal on this one.

- **`remotesimd`** runs beside the simulator. It streams the simulator's screen and sound and
  takes input for it.
- **`remotesim`** runs where you sit. It draws the screen in the terminal, plays the sound, and
  sends back what you do with the mouse and keyboard.

```
laptop                                         Mac with the simulator
┌─────────────────────────┐   gRPC (TCP)      ┌──────────────────────────────┐
│ remotesim               │ ─ describe ─────▶ │ remotesimd                   │
│  terminal (kitty        │ ─ stream ───────▶ │  idb's libraries             │
│  graphics), speakers    │ ─ input ────────▶ │   screen: framebuffer → HEVC │
│                         │                   │   sound: Core Audio tap →    │
│                         │ ◀═ QUIC (UDP) ═══ │          Opus                │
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

`remotesim --help` lists the options: `--no-control` to only watch, `--no-audio`, `--chroma 420`
for a Mac that cannot decode HEVC 4:4:4, `--fps`, `--scale`, `--bitrate`, and logs for measuring.

## Building

The client is pure Swift:

```sh
swift build -c release --product remotesim
```

The server drives the simulator through [idb](https://github.com/facebook/idb)'s libraries, which
this package takes as a built libraries package. It needs four changes to idb's video stream that
are not in idb yet; they are the `remotesim-essentials` branch of
[patskovn/idb](https://github.com/patskovn/idb), four commits on top of idb's `main`:

1. Read a simulator frame again when the Simulator drew into it meanwhile (torn frames).
2. Push a simulator frame when it is presented, not on a pacer's deadline.
3. Push the frame and the keyframe a full consumer had no room for.
4. Encode HEVC at 4:4:4 when a stream asks for it.

The first three are fixes this server works without, only worse. The fourth adds the option the
server's code names, so the server does not compile against an idb without it.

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
| `Proto/remotesim.proto` | The three calls a client makes: `Describe`, `Stream`, `Input`. |
| `Sources/RemoteSimProtocol` | Swift generated from it (`Scripts/generate-proto.sh`), checked in. |
| `Sources/RemoteSimWire` | The bytes of the QUIC session that carries frames and audio, for both ends. |
| `Sources/RemoteSimServer` | The server: the gRPC service, the QUIC session, audio capture, the device's body. |
| `Sources/remotesimd` | The server's executable. |
| `Sources/remotesim` | The client: terminal drawing, input, audio playback. |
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
