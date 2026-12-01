# Helm

Helm 0.5.0 is a local-first macOS multi-agent orchestrator for running native AI agent sessions (Claude Code, Codex, Pi) across the machines you own over Tailscale. Start in **Team Chat** (`@Agent` or `@all`), coordinate teammates via a shared **Work Ledger** and persistent **Mailboxes**, create scheduled or webhook-triggered **Automations & Bots**, and connect Macs, Linux boxes, or Windows PCs from the **Machines** view. Default views stay calm and attention-first; toggle **Advanced** anytime to inspect live cross-machine execution.

- **Projects** start with Compass, the coordinating agent. Add specialists from the sidebar or enter a project goal to run work in the background. Holds appear in chat for review.
- **Settings** has three tabs for CLI accounts, sandbox and VM configuration, and updates. The sidebar also checks for GitHub releases.
- **Engines** include local CLI providers (Claude, Codex, Agy, and Pi), direct HTTP, Apple Foundation Models, and a deterministic Mock provider for offline testing.

## Install

Download the latest published Apple Silicon installer from [GitHub Releases](https://github.com/sushilk1991/helm/releases/latest) and drag Helm into Applications. Helm requires macOS 15 or later. Apple Foundation Models requires macOS 26 or later and a supported Mac. The v0.5.0 installer is named `Helm-0.5.0-arm64.dmg`.

## Build and test

Use Xcode with Swift 6.4, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Python 3 for E2E. Headless browser checks require Chrome. VM checks use Alpine ARM64 assets, which you can fetch with `bash scripts/bootstrap_vm_assets.sh`.

```bash
swift test
bash scripts/build_and_sign.sh
xcodegen generate
xcodebuild -project Helm.xcodeproj -scheme Helm -configuration Debug -derivedDataPath .build/DerivedDataXcode build
./e2e/run_e2e.sh --tier 1 --strict
./e2e/run_e2e.sh --tier 2 --strict
```

`build_and_sign.sh` builds and ad-hoc signs `helmctl`. Run `.build/debug/helmctl --help` for CLI commands. See [Architecture](docs/ARCHITECTURE.md) for orchestration, persistence, and isolation details.
