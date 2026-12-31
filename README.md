# Akroma

A Matrix chat client for the Linux desktop, modeled on GNOME's
[Fractal](https://gitlab.gnome.org/World/fractal). It is written in Zig on
the [zui](https://github.com/gro-a-tog/zui) GUI toolkit and styled with the
[Meniscus](https://github.com/gro-a-tog/meniscus) design language. It talks
to Matrix through [matrix-sdk](https://github.com/gro-a-tog/matrix-sdk),
which gets its end-to-end encryption from
[olm](https://github.com/gro-a-tog/olm).

## Status

Akroma is early work. It signs in to a real homeserver with a user
name and password, and it can also run on built-in demo data with no
server and no account.

Its automated tests run against matrix-sdk's fake homeserver. Sign-in,
media and device verification were also checked in the running app
against a local Synapse 1.167 server. The app has not been tested against
a public homeserver.

## Features

- **Sign-in.** Homeserver, user name and password. The app looks the
  server up from its name through `/.well-known/matrix/client`. It keeps
  the account between runs and opens it at the next launch.
- **Rooms.** The list puts the newest activity first. Each room shows its
  avatar, last message and time, and its unread and highlight counts. A
  field filters the list by name. Invites have a section of their own,
  with who sent them, and you join or decline them. You can create a
  private encrypted room, invite people and leave a room.
- **Timeline.** Day separators, messages grouped by sender, replies,
  edits, reactions, read receipts and typing notices. Formatted messages
  show headings, lists, quotes, code, tables, spoilers and links. Older
  history loads as you scroll up, with no jump, and each room reopens
  where you left it. The mouse selects text within a message and across
  several, and Ctrl+C or the message's menu copies it.
- **Composer.** Enter sends and Shift+Enter starts a new line. Markdown
  goes out as HTML, as Element sends it. A message's menu reacts, replies,
  edits, copies and deletes. What you leave unsent waits in its room, also
  after you close the app.
- **Media.** Avatars, pictures with a full-size viewer, and files that you
  save through the desktop's file chooser. MP4 and WebM videos and sound
  files play in the timeline, and videos also play full screen. You send
  files from the file chooser or by pasting, with upload progress and a
  retry. Encrypted pictures, videos and sounds are decrypted into memory,
  never into a file.
- **Encryption and verification.** At the first sign-in the app sets up
  cross-signing, secret storage and key backup, and shows the recovery key
  once. A new device is verified by emoji from another device, or unlocked
  with the recovery key or passphrase. It then restores the key backup and
  reads the history from before. You verify other people by emoji from the
  members panel. Messages from unverified or unknown devices carry a mark.
  Signing out warns you when the backup lacks some of your keys.
- **Members.** Admins, moderators and everyone else, each with their
  verification state. Menus offer only what the room's power levels allow.
- **Desktop.** Notifications for messages in rooms you are not looking at,
  following the server's push rules. Clicking one opens its room. The
  color scheme follows the desktop's light or dark setting. A narrow
  window shows one pane at a time, as Fractal does. Every action has a
  key.

## Not yet supported

- Single sign-on, OIDC sign-in and registration. Sign-in takes a password.
- Joining a room by its address or from the room directory. The app joins
  only rooms it is invited to.
- Spaces, a thread view, message search, and voice and video calls.
  Messages in a thread show in the main timeline.
- Kicking and banning, and changing a room's name, topic or avatar.
- Editing your profile, and more than one account at a time.
- X11, macOS and Windows. zui draws only on Wayland so far.
- An icon. The desktop entry that `zig build` installs names none.

## Requirements

- Linux with a Wayland compositor, and a GPU with a Vulkan 1.3 driver.
- Akroma follows Zig master. This version is tested with 0.18.0-dev.2036
  ([x86_64 Linux](https://ziglang.org/builds/zig-x86_64-linux-0.18.0-dev.2036+f914f9f60.tar.xz)),
  the newest build on ziglang.org on 2026-12-29, and needs that build or a
  newer one.
- pkg-config, and these system packages with their headers, by their
  pkg-config names: `wayland-client`, `wayland-cursor`, `wayland-scanner`,
  `wayland-protocols`, `xkbcommon`, `vulkan`, `fontconfig`, `freetype2`,
  `harfbuzz` and `libpipewire-0.3`. zui's build links the libraries and
  reads the Wayland protocol files, finding each through pkg-config.
  PipeWire must be 1.4 or newer. Ubuntu 24.04 has 1.0.5, which is too old.
- git, for `zig build lint`.

At run time the app uses the XDG desktop portal for the file chooser,
notifications, opening links and the desktop's color scheme. It plays
sound through PipeWire. It keeps the key that encrypts the account's data
in the desktop's Secret Service, such as GNOME Keyring. On a desktop
without one, it keeps that key in a file beside the data, where it protects
nothing from someone who copies both.

## Build and run

```sh
git clone https://github.com/gro-a-tog/akroma
cd akroma
```

The first build fetches the libraries, each pinned by commit, and compiles
them from source, FFmpeg and SQLite among them. If it stops with
`HttpConnectionClosing`, GitHub closed a connection while Zig was fetching.
Run the same command again, and it goes on from there.

Run the app on the demo data:

```sh
zig build run -- --demo
```

The form already holds the demo server, `example.org`. Sign in as `demo`
with the password `demo`. The demo account has 28 rooms, a few of them
invites, and its other members post, react and type while the app runs.

To sign in to a real homeserver, leave out `--demo`:

```sh
zig build run
```

Type the server's name, such as `example.org`, or its full URL. A server
on plain HTTP needs the scheme, as in `http://localhost:8008`.

For a release build, which installs the program as
`zig-out/bin/akroma`:

```sh
zig build -Doptimize=ReleaseFast
zig-out/bin/akroma
```

`-Dstrip` leaves debug information out of the program.

A click on a notification brings the window forward when the desktop finds
Akroma's desktop entry, which the build installs beside the program. With
`--prefix ~/.local` both go where the desktop looks for them.

To change a library along with the app, clone it beside this repository and
name it with `--fork`. The build then takes your checkout in place of the
pinned commit:

```sh
zig build run --fork=../zui --fork=../matrix-sdk -- --demo
```

## Run with Nix

On x86_64 Linux with Nix and flakes turned on:

```sh
nix run github:gro-a-tog/akroma -- --demo
```

The first run compiles everything from source and can take most of an hour.
In a checkout, `nix develop` opens a shell with the right build of Zig and
every system library, where `zig build` and `zig build test` work.

Outside NixOS, `nix run` uses your system's graphics driver and libraries, so
the libraries listed under Requirements must be installed, without headers.

## Command-line options

| Option | What it does |
|---|---|
| `--light`, `--dark` | Uses that color scheme over the desktop's. |
| `--demo` | Runs on the built-in demo data, with no homeserver. |
| `--now=<ms>` | Starts the clock at this time, in milliseconds since the Unix epoch, so that every run shows the same times. |

These need `--demo`, and set up a state for a screenshot or a check:

| Option | What it does |
|---|---|
| `--signed-in` | Starts signed in as the demo account. |
| `--room=<id>` | Starts in the room with this id, such as `!random:example.org`. |
| `--members` | Opens the members panel of the room that `--room` names. |
| `--still` | Stops the demo's other members from posting, reacting and typing. |

## Keys

| Key | What it does |
|---|---|
| Ctrl+K | Finds a room. |
| Alt+Up, Alt+Down | Goes to the previous or next room. Ctrl+Page Up and Ctrl+Page Down do the same. |
| Alt+1 to Alt+9 | Goes to the room at that place in the list. |
| Ctrl+I | Shows or hides the members. |
| Ctrl+Shift+L | Leaves the room, after asking. |
| Alt+Left | Goes back to the room list in a narrow window. |
| Enter | Sends, or opens the menu of the focused message. |
| Shift+Enter | Starts a new line. |
| Escape | Stops replying or editing. |
| Ctrl+C | Copies the selected text. |
| Ctrl+V | Pastes text, a picture or files. |
| Ctrl+Shift+V | Pastes text only. |
| F | Shows a video full screen, or leaves full screen. |
| Ctrl+/ | Lists these keys in the app. |

## Where it keeps data

- `$XDG_DATA_HOME/akroma/`, or `~/.local/share/akroma/` when
  that is unset, holds a directory for each account. It contains
  matrix-sdk's SQLite store, which holds the messages, the rooms, the access
  token and the device's keys, and `drafts/`, with what you typed and did not
  send. The key in the Secret Service encrypts both. A draft goes when you
  send it, empty the box or leave the room. Directories have mode 0700 and
  files 0600. Signing out deletes the account's directory and its key.
  A store of an older Akroma is encrypted at the first start. One that is
  too damaged for that, or that the disk has no room to encrypt, stays in
  plain text. The window says so, and the next start tries again.
- One Akroma at a time has that directory open. Starting Akroma again
  brings the open window to the front, or marks it where the compositor
  raises no window by itself, as when you start it from a terminal. Without
  a session bus, or with an `$XDG_DATA_HOME` of your own, the second window
  says that Akroma is open, and opens the account once the first one closes.
- `$XDG_RUNTIME_DIR/akroma/` holds matrix-sdk's media cache for the
  current run. An encrypted file waits there as ciphertext while its hash
  is checked. The app deletes its directory when it exits, and a later run
  deletes one that a crash left behind. Without `$XDG_RUNTIME_DIR`, the
  directory goes in `/tmp`.

Earlier versions encrypted only the device's keys and the drafts, and kept
the messages and the access token in plain text. The first start of this
version encrypts such an account, which takes as much free disk space as its
store does.

- The old text can stay in free blocks of the disk until something writes
  over it. If someone may have read your disk, sign out and in again.
- An earlier version cannot open the encrypted store. It shows the sign-in
  page, and an account that you sign in to there replaces this one.

An account that does not open stays on the disk, and the sign-in page says
why. Akroma deletes it when you sign out, or at the first start after
you signed in to another in its place.

## Build and test

| Command | What it does |
|---|---|
| `zig build` | Builds the app and installs it as `zig-out/bin/akroma`, with its desktop entry in `zig-out/share/applications`. |
| `zig build run -- [options]` | Builds the app and opens its window. |
| `zig build test` | Tests the model, the demo and homeserver sources, and the views, and builds the program. The views run in zui's test harness, which needs no display. The homeserver source runs against matrix-sdk's fake homeserver over HTTP on 127.0.0.1. |
| `zig build test -Dtest-filter=<text>` | Runs only the tests whose names contain the text. |
| `zig build lint` | Runs zlinter over the source with the rules that zui uses. The linter is a separate package in `lint/`, which fetches zlinter. |

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).

The icons in `src/icons/` come from Lucide 0.468.0, under the ISC license
in [src/icons/LICENSE](src/icons/LICENSE). The program links FFmpeg
through zui, under the LGPL 2.1 or later.
