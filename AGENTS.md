# Working in this repository

Akroma is a Matrix client: a chat app in the manner of GNOME Fractal, built
on zui (https://github.com/gro-a-tog/zui) and styled by the Meniscus design
language, whose sheets live in meniscus
(https://github.com/gro-a-tog/meniscus). It talks to Matrix through
matrix-sdk (https://github.com/gro-a-tog/matrix-sdk), whose end-to-end
encryption comes from olm (https://github.com/gro-a-tog/olm). The build
pins each by commit, and `zig build --fork=../zui` takes a checkout in place
of the pinned zui, as the README shows. After a change to a pin, run
`python3 nix/pin.py packages`, since the flake pins the same packages. Akroma
is the real program that finds what zui's examples miss. This file holds the
rules the code cannot tell you.

## Linux first

The app starts on Linux, before zui reaches other platforms, and its front
end comes before its data. zui's `docs/roadmap.md` records the decision,
made on 2026-12-16.

## zui is a library this app uses

The app takes zui as a pinned package, as any program would take it, and
uses only what zui offers to programs. It edits nothing in zui, matrix-sdk
or olm. Where zui lacks something the app needs, or does it wrongly, the app
does not work around it in silence: the gap goes to zui, with the file and
line of zui that shows it and what the app does meanwhile, and the
maintainer decides whether zui takes it on. A general CSS
feature that Meniscus needs is built in zui by its specification, never as a
special case.

## Speed is zui's point, so it is this app's

- Work follows what changed. A view's body runs when its props or the part
  of the model it reads change, as `docs/design.md` of zui says.
- No frame does work that grows with the length of a history or the number
  of rooms. The timeline is a virtual list, zui's `measuredList`.
- Speed means how the built program runs. Build times are no measure.

## Zig master is the only Zig

The project follows Zig master, as zui does. zui's `AGENTS.md`, under "Zig
master is the only Zig", lists what remembered Zig gets wrong. The installed
std is the source of truth (`zig env` prints `std_dir`). Study it before
every write to a Zig file, model your code on the std code that does the same
kind of thing, and name that file when you explain a choice.

## Name things the way std does

- Namespaces group, and a prefix on a Zig name is a defect.
- Functions are camelCase and verb-first, and booleans read `isX` or `hasX`.
- Values are snake_case, and types are TitleCase.
- Pass context: no global client, no global `io`, no global window.
- No runtime interface (a `VTable`) without the maintainer's approval.

## Comments

Comments follow std's. A doc comment states the contract in one to three
lines: what the declaration does or returns, who owns memory, what its
errors mean. An inline comment says why when the code cannot: a
specification section, a constraint of a platform or library, an
invariant. History, dates, incidents and the paths of notes outside the
code belong in commit messages, since a reader of the code cannot use
them.

## Libraries

Libraries come from the project's repositories at
`https://github.com/gro-a-tog`, fetched by commit, after a proof in a
scratch directory that they build with the installed compiler. Ask the
maintainer before a library from anywhere else. No Rust software, ever.

## Proof

A change is done when you have run it and seen it work: `zig build test`,
`zig build lint`, and for what a user sees, a screenshot of the window.

- A window runs only inside an isolated compositor, such as zui's
  `tools/compositor/compositor.sh`, never on the user's own desktop. Nothing reaches the user's session bus, keyring, notifications,
  PipeWire or speakers.
- No proof signs in to a real Matrix account, since that needs a person's
  credentials. The app runs on its demo source, or later on matrix-sdk's
  fake homeserver.
- Stop only your own processes, by their ids. Never stop a process by a
  name or a pattern.
- Evidence goes under `.verify/`, which git ignores.

## Commits

Write the subject in the imperative and the body as whole sentences in
active voice, saying why. Leave out AI attribution lines. The branch is
`master`. Never push.
