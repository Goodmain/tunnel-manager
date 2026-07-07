# Tunnel Manager

A macOS menu bar app for managing AWS port-forwarding tunnels — one click per
connection, self-healing, always visible in the menu bar.

<p align="center">
  <img src="content/statusbar_view.png" alt="Menu bar popover showing tunnels with live state and uptime" width="420">
</p>

Tunnels run over SSM through several transports:

- **ECS task** — port-forward through a Fargate/EC2 task via ECS Exec
  (`ecs:<cluster>_<taskId>_<runtimeId>` target, resolved automatically at every
  start so it survives deploys)
- **SSM bastion** — a managed EC2 instance
- **EC2 Instance Connect endpoint**
- **Plain SSH** jump host

MFA assume-role is built in: the app calls `sts assume-role` itself, caches the
temporary session in memory (never on disk), and can fill the one-time code from
**1Password CLI** (Touch ID) — no `aws-vault` required.

## Features

- Menu bar only — no Dock icon (`LSUIElement`); glyph shows a green count while
  tunnels are active, blinks while connecting.
- Connections with name, environment badge (dev/staging/prod), AWS profile,
  transport, host and ports; ordered A–Z everywhere.
- Per-connection state: idle / connecting / active (with uptime) / error, with
  classified error messages (expired SSO, missing MFA serial, port in use,
  target not connected, …).
- Auto-reconnect with configurable attempts and delay; auth errors don't burn
  retries; refused ECS targets are rotated on the next attempt.
- Sleep/wake aware — tunnels stop at sleep (suspended sessions lie), restart
  after wake, and a single MFA code restores all of them.
- Staged **connection test** in the editor: credentials → target resolution →
  a real short-lived port-forward, torn down on success.
- Notifications on connect/drop/failure (with a test button in settings).
- Per-tunnel logs at `~/Library/Logs/TunnelManager/` with 1 MB rotation and
  automatic cleanup when tunnels are deleted or renamed.
- In-app update check against GitHub Releases.
- Export/import of tunnel definitions (`tunnels.json`, no credentials inside).
- Light/dark/system theme.

## Install

Via Homebrew (recommended):

```bash
brew tap Goodmain/tunnel-manager
brew install --cask tunnel-manager
```

Upgrade / uninstall:

```bash
brew upgrade --cask tunnel-manager
brew uninstall --cask tunnel-manager
```

To build from source instead, see [Build & run](#build--run).

## Requirements

- macOS 14+
- [`aws` CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [`session-manager-plugin`](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
- optional: [`1password-cli`](https://developer.1password.com/docs/cli/) for
  Touch ID MFA codes

```bash
brew install awscli
brew install --cask session-manager-plugin 1password-cli
```

The app resolves tools from `/opt/homebrew/bin`, `/usr/local/bin` and `/usr/bin`;
missing ones can be installed from **Settings → AWS → Dependencies**.

AWS side: profiles live in `~/.aws/config`. For MFA assume-role profiles, set
`mfa_serial` on the profile or its `source_profile` (the app inherits it through
the chain, aws-vault style). `region` is inherited the same way; tunnels only
need a region when the profile chain has none. ECS targets must have
**ECS Exec enabled** (`enableExecuteCommand`) and your IAM principal needs
`ssm:StartSession`.

## Build & run

```bash
open TunnelManager.xcodeproj
```

Set your signing team, then **⌘R**. The app launches into the menu bar
(no window — by design).

> App Sandbox is **off**: the app must launch external CLIs, which a sandbox
> forbids. This also means it is not distributable via the Mac App Store.
> Launch-at-login (`SMAppService`) requires the app to be code-signed and run
> from a stable path such as `/Applications`.

## Usage

1. Click the menu bar icon → gear → **Tunnels** → **Add tunnel** → fill in the
   connection (use **Test connection** to verify end-to-end) → **Save**.
2. In the popover, press play on a tunnel. If the profile needs MFA, the code
   is fetched from 1Password automatically, or a prompt appears.
3. Connect your client to `127.0.0.1:<localPort>`.

Hover a row in **Settings → Tunnels** to edit or delete.

## Project layout

```
TunnelManager/
├── TunnelManagerApp.swift        @main entry, status bar label
├── Models/
│   └── Tunnel.swift              Tunnel, Transport, TunnelState
├── Services/
│   ├── TunnelController.swift    engine: registry, MFA gate, sleep/wake, persistence
│   ├── TunnelProcess.swift       per-tunnel subprocess, reconnect, log rotation
│   ├── TunnelCommandBuilder.swift transport → CLI command
│   ├── ECSTargetResolver.swift   list-tasks → describe-tasks → exec-ready container
│   ├── MFACredentialService.swift sts assume-role + in-memory session cache
│   ├── OnePasswordService.swift  op item get --otp
│   ├── ConnectionTester.swift    staged editor test
│   ├── SSOLoginService.swift     aws sso login
│   ├── DependencyChecker.swift   tool discovery + brew install
│   ├── UpdateChecker.swift       GitHub releases
│   ├── TunnelNotifier.swift      user notifications
│   └── AWSConfig.swift           ~/.aws/config parser, profile chains, regions
├── Views/
│   ├── MenuBarView.swift         popover
│   ├── SettingsView.swift        settings window, tunnel editor
│   └── Theme.swift               palette, reusable controls
└── Assets.xcassets               AppIcon, StatusBarIcon (template)
```

Design sources for the icons (SVG) live in [`Assets/`](Assets/); the app bundles
only the rasterized asset catalog.

## License

MIT — see [LICENSE](LICENSE).
