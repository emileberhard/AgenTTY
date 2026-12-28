# AgenTTY

AgenTTY is a Ghostty-based SSH terminal for iPhone and iPad, built for working
with coding agents from your phone. It combines a native terminal renderer,
a keyboard with shell shortcuts, persistent tmux sessions, voice dictation,
and notifications when an agent finishes a turn. Requires iOS or iPadOS 26+.

## How it works

The app connects to your computer over SSH using a key stored in the iOS
Keychain. It installs an isolated runtime under `~/.agentty`, including tmux,
agent hooks, and a notification helper. Shells keep running on the host when
the phone disconnects. Direct SSH is preferred; automatically paired hosts can
also use an end-to-end SSH connection carried through the relay.

The custom keyboard supports modifier slide chords and a spacebar shell
switcher. You can use the system keyboard instead, or a hardware keyboard on
iPad. Themes apply to both the terminal and native chrome. Shortcuts can run
commands in the background or open a new shell.

## Connect a host

Choose Hosts in the app. Automatic Setup uses a short-lived QR code or pairing
code from the host:

```bash
npx -y @agentty-app/pair
```

Manual Setup exports your public key for `authorized_keys`. Password Setup
uses a password once to install a key, then saves the host with key authentication.
Host-key changes require your confirmation.

## Self-host

The app, relay, pairing CLI, notifier, and connector sources live here. An
Apple Developer account is needed to sign a device build with push, App Groups,
and CloudKit capabilities. Configure your own service endpoints and Apple
identifiers in the ignored `Config/Local.xcconfig`; example values never grant
access to the official services. See [Self-hosting](docs/self-hosting.md).

The official App Store build includes a five-hour foreground-use trial and a
one-time lifetime unlock. Dev and Exp builds bypass that gate. Developer AI
credentials and automatic bootstrap hosts are optional local inputs, excluded
from App Store builds and from this repository.

## Development

Use an Apple Silicon Mac with the Xcode that `.xcode-version` names and Just.
Rust helpers use `rust-toolchain.toml`; the pairing CLI uses the Bun version in its `package.json`. Dependencies are pinned in `AgenTTY.xcodeproj` and its
`Package.resolved`, and the package lockfiles.

```bash
just build                # unsigned simulator app build; no private configuration
just test                 # iOS unit tests on the newest installed simulator
just ui-previews          # renders the app's screens into .local/ui-previews/sheet.jpg
just test-backend         # relay tests
just test-notify-helper
just test-host-connector
just test-host-shell
cd tools/agentty-host && bun install --frozen-lockfile && bun run test
```

The ordinary build downloads and verifies the reviewed GhosttyKit release
asset. Explicit vendor rebuilds use the pinned source and toolchain in the
Justfile.

[AGENTS.md](AGENTS.md) records ownership and invariants;
[docs/architecture.md](docs/architecture.md) explains the boundaries.
[Release instructions](docs/agent-guides/ci-pipeline.md) distinguish hosted
checks, TestFlight upload, operator deployment, and App Store submission.

## License, name and icon

AgenTTY-owned code is [PolyForm Shield 1.0.0](LICENSE), a source-available
license. Read, run, modify, self-host and redistribute it subject to its terms,
including its restriction on competing products. This is not an OSI open-source
license. The AgenTTY name and icon are reserved: distributed forks must use
their own branding.

Third-party components retain their own licenses. The full
[acknowledgements](THIRD-PARTY-NOTICES.txt) also ship in Settings and with the
managed host runtime. Ghostty, libxev, SpeechKit and the SSH fork retain their
respective upstream licenses.

## Privacy and security

[PRIVACY.md](PRIVACY.md) describes local storage, relay traffic, analytics,
dictation, notifications, Sentry, and the optional private iCloud library.

Report vulnerabilities privately through
[GitHub security advisories](https://github.com/emileberhard/AgenTTY/security/advisories/new).
Keep credentials, personal terminal content and host details out of public issues.

For help and private support, see [SUPPORT.md](SUPPORT.md).
