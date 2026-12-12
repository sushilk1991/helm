# Helm

Helm coordinates coding agents from a Mac. Team Chat keeps work visible as a checklist. The hub can dispatch ordinary native sessions to paired computers on your tailnet, and Helm Remote lets you monitor work and resolve holds from an iPhone.

- **Projects** start with Compass, the coordinating agent. Add specialists from the sidebar or enter a project goal to run work in the background. Holds appear in chat for review.
- **Settings** has three tabs for CLI accounts, execution safety, and updates. The sidebar also checks for GitHub releases.
- **Engines** include local CLI providers (Claude, Codex, Agy, and Pi), direct HTTP, Apple Foundation Models, and a deterministic Mock provider for offline testing.

## Build & review · development build

1. Open a dedicated Git checkout with an initial commit. Add an unpinned Codex CLI agent and use a project with workspace write access.
2. In Team Chat choose **Build & review**. Enter one feature or fix per line, up to 20. **Apply a skill** adds editable guidance for a regression, feature or simplification. Ordinary chat stays separate.
3. Select the test suite for a trusted project. Helm can run `swift test`, `npm test` or `python3 -B -m unittest discover` on the host after each item. These execute repository code with your account’s permissions. The default runs a Git whitespace check and a read-only model review without a host suite.
4. Open the progress strip to see all items. Select one for the result, tests and files. **Stop** pauses work and **Resume checklist** restarts the unfinished item. **Cancel checklist** or **Abort** cancels the remaining items. Already written files stay on disk.

Each item uses a fresh local Codex writer and a separate read-only Codex session. A failing suite or rejected review sends feedback to the writer for up to three attempts before a hold. Malformed evidence or a provider error pauses work for inspection. A passing review is a model judgment. The selected host suite must also exit successfully. Review the final Git diff and untracked files yourself before merging. Helm never automatically merges checklist work. Keep other writers out of this checkout, including projects pointed at the same folder.

## Recurring goals · development build

On the hub Mac, open **Automations**. Choose **Competitor research**, **Watch CI**, **Fix a regression** or **New Automation**. Choose one local Codex agent with no machine pin. Give it a goal, acceptance criteria and a schedule. Ordinary **Prompt** automations still use Team Chat.

- **Monitor** reads the workspace and records changes in chat and History. Enter a GitHub owner/repository to include the latest five Actions runs and five open issues via authenticated `gh-axi`. A completed observation says nothing about whether CI passed. Live web search is optional and sends queries off the Mac. Use a public workspace for competitor research.
- **Improve** requires a clean, trusted, dedicated Git checkout. The planner can report the goal met, identify a blocker or send one change through Build & review. A reported goal met is a planner judgment. A patch gets a separate reviewer. **Review changes** shows the current checkout relative to HEAD and lists untracked files. Every Improve run pauses its schedule. Inspect and integrate or discard the patch before resuming. No automatic publishing or release.
- The Mac app checks schedules while open. For unattended monitors, run the following against the same database from a recurring job in the logged-in user session. Without `--monitors-only`, a tick can also start due Improve jobs. Manual Run works even while a schedule is paused. Interrupted runs pause for inspection. Each project can have one active automation per database.

```sh
helmctl --db "$DB" loop add --mode monitor --project "$PROJECT" --agent "$AGENT" \
  --title "Watch CI" --goal "Report failing runs and new regressions with links" \
  --hours 24 --github "$REPO"
helmctl --db "$DB" loop tick --monitors-only
helmctl --db "$DB" loop list
helmctl --db "$DB" loop history --id "$ID"
```

Use `loop run`, `loop pause` or `loop resume` with the same ID. Omit `--hours` for manual runs. For Improve, use `--mode improve` and optionally `--suite swift|python|npm`. Python discovery starts in `tests/` when present. The CLI scheduler only checks existing schedules. It does not install a background service.

## Machines and Helm Remote · development build

- **Pair each client.** Open **Machines → Add Machine** on the hub. New connections require a one-time code, including the web console. Use **iPhone** for phone codes. Remove any old devices you no longer trust. Existing pairings remain valid until removed. Update both ends together and back up the database before opening this build. It migrates to schema 8.
- **Run remote sessions.** Mac nodes expect `~/Code/<project-folder>`. Re-pair older nodes that advertised a different root. For Python runners pass the parent of your project folders via `--workspace`. A requested machine must offer the chosen CLI and folder. Helm does not copy files, synchronize Git revisions or merge work between machines. Use the same branch and revision before handing off.
- **Reconnect.** After first pairing, `helmctl node join --hub <same-url>` reuses the local credential. The Mac app and CLI share `~/.helm-client.json`. Run one runner per pairing. Keep the hub private and restrict network access to trusted devices.
- **Use an iPhone.** Generate the Xcode project and run the HelmRemote scheme on iOS 18 or later. A device build requires signing. Connect both devices to the same tailnet. Direct a private Tailscale Serve HTTPS origin to the running hub, normally port 7420. Enter the origin such as `https://mac.tailnet.ts.net` and the iPhone pairing code. The app stores its credential in Keychain. For a disconnected preview, use the Debug launch argument `--demo`.
- **Resolve a hold.** The phone shows project names, task details, evidence, active work and decisions across the hub. Confirm approval, retry or abort after inspecting the impact. A decision can restart held checklist work. Disconnect forgets the local token. Remove the device in Machines to revoke access on the hub. Phone clients cannot launch arbitrary jobs or act as compute nodes.

## Install

Download the latest published Apple Silicon installer from [GitHub Releases](https://github.com/sushilk1991/helm/releases/latest) and drag Helm into Applications. Helm requires macOS 15 or later. Apple Foundation Models requires macOS 26 or later and a supported Mac. The v0.6.3 installer is named `Helm-0.6.3-arm64.dmg`.

## Build and test

Use Xcode with Swift 6.4, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Python 3 for E2E. Headless browser checks require Chrome.

```bash
swift test
bash scripts/build_and_sign.sh
xcodegen generate
xcodebuild -project Helm.xcodeproj -scheme Helm -configuration Debug -derivedDataPath .build/DerivedDataXcode build
./e2e/run_e2e.sh --tier 1 --strict
./e2e/run_e2e.sh --tier 2 --strict
```

`build_and_sign.sh` builds and ad-hoc signs `helmctl`. Run `.build/debug/helmctl --help` for CLI commands. See [Architecture](docs/ARCHITECTURE.md) for orchestration, persistence, and isolation details.
