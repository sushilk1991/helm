# Helm

Helm coordinates coding agents from a Mac. Team Chat keeps work visible as a checklist. The hub can dispatch ordinary native sessions to paired computers on your tailnet, and Helm Remote lets you monitor work and resolve holds from an iPhone.

- **Projects** start with Compass, the coordinating agent. Add specialists from the sidebar or enter a project goal to run work in the background. Holds appear in chat for review.
- **Settings** has three tabs for CLI accounts, execution safety, and updates. The sidebar also checks for GitHub releases.
- **Engines** include local CLI providers (Claude, Codex, Agy, and Pi), direct HTTP, Apple Foundation Models, and a deterministic Mock provider for offline testing.

## Give Team Chat a task

On the hub Mac, pick **Chat & tasks** in the composer or type the command and goal in one message. Send another task while the first runs. Open **Automations** for the queue, results and schedule controls. Plain messages, DMs, bots and incoming webhooks keep their existing behavior.

| Team Chat example | What Helm does |
| --- | --- |
| `/do Fix the export rounding bug and test negative values.` | Plans against committed HEAD. Writes locally by default. Under memory pressure Auto may send the tracked tree to an idle, up-to-date paired Mac. A selected machine stays pinned. |
| `/local Fix the import crash and add a regression test.` | Uses the same isolated branch and review loop with the writer on this Mac. |
| `/research https://example.com/ Suggest three GEO improvements with evidence.` | Reads the page in a fresh browser, runs public research and stops. |
| `/daily Find two ASO changes worth discussing. Cite sources. Ideas only.` | Starts now and repeats every 24 hours. Results stay in Helm. |

Put a public HTTPS URL first to request a live page read. Supply only public information. If navigation fails, Helm labels its public-search fallback. Browser text is untrusted input. These research tasks have no posting or account tools. The browser uses a disposable profile on the host network. Only open trusted destinations.

Chat builds require a Git repository with write access and a supported suite in HEAD. Helm looks for a Swift package, npm test script or Python unittest files. Tests run with your user permissions. Use trusted projects and paired computers only. Use `/local` to keep the checkout on the hub. Both modes share code with the selected model services.

Helm uses the signed-in ChatGPT and Claude CLI subscriptions for these actions. It reuses an unpinned Codex project profile or adds one as the task owner. Local builds prefer Codex and use a fresh Claude reviewer when available. One subscription can cover both roles in separate processes. Helm checks sign-in and responds to reported quota and login errors. It does not predict remaining usage. A provider switch discards partial edits. Failed tests and rejected patches go to the writer for correction. Missing evidence stops delivery.

The first three cycles can run back to back. After that an unfinished goal with a verified advance continues hourly. A completed or blocked build pauses. Review the local `helm/goal-…` branch before merging. Auto withdraws a job after 25 seconds without pickup or 60 seconds without progress and can try locally. A pinned writer follows the retry rules below.

The operator CLI uses the same queue. Omit `--wait` for a durable enqueue, then keep the hub app or scheduled `loop tick` running. With `--wait` the CLI returns the last turn of the initial burst. A busy project stays queued.

```sh
helmctl --db "$DB" chat send --project "$PROJECT" --channel crew --content "/do Fix the export bug and add a test" --wait
helmctl --db "$DB" chat send --project "$PROJECT" --channel crew --content "/research Find two ASO ideas with public sources" --wait
```

## Build & review · manual checklist

1. Open a dedicated Git checkout with an initial commit. Add an unpinned Codex CLI agent and use a project with workspace write access.
2. In Team Chat choose **Chat & tasks → Manual checklist**. Enter one feature or fix per line, up to 20. **Apply a skill** adds editable guidance for a regression, feature or simplification. Ordinary chat stays separate.
3. Select the test suite for a trusted project. Helm can run `swift test`, `npm test` or `python3 -B -m unittest discover` on the host after each item. These execute repository code with your account’s permissions. The default runs a Git whitespace check and a read-only model review without a host suite.
4. Open the progress strip to see all items. Select one for the result, tests and files. **Stop** pauses work and **Resume checklist** restarts the unfinished item. **Cancel checklist** or **Abort** cancels the remaining items. Already written files stay on disk.

Each item uses a fresh local Codex writer and a separate read-only Codex session. A failing suite or rejected review sends feedback to the writer for up to three attempts before a hold. Malformed evidence or a provider error pauses work for inspection. A passing review is a model judgment. The selected host suite must also exit successfully. Review the final Git diff and untracked files yourself before merging. Helm never automatically merges checklist work. Keep other writers out of this checkout, including projects pointed at the same folder.

## Recurring goals · development build

On the hub Mac, open **Automations**. Choose **Competitor research**, **Watch CI**, **Fix a regression** or **New Automation**. Choose one local Codex agent with no machine pin. Give it a goal, acceptance criteria and a schedule. Ordinary **Prompt** automations still use Team Chat.

- **Monitor** reads the workspace and records changes in chat and History. Enter a GitHub owner/repository to include the latest five Actions runs and five open issues via authenticated `gh-axi`. A completed observation says nothing about whether CI passed. Live web search is optional and sends queries off the Mac. Use a public workspace for competitor research.
- **Improve** requires a clean, trusted, dedicated Git checkout. The planner can report the goal met, identify a blocker or send one change through Build & review. A reported goal met is a planner judgment. A patch gets a separate reviewer. **Review changes** shows the current checkout relative to HEAD and lists untracked files. Every Improve run pauses its schedule. Inspect and integrate or discard the patch before resuming. No automatic publishing or release.
- The Mac app checks schedules while open. For unattended monitors, run the following against the same database from a recurring job in the logged-in user session. Without `--monitors-only`, a tick can also start due Improve and Continuous jobs. Manual Run works even while a schedule is paused. Interrupted runs pause for inspection. Each project can have one active automation per database.

```sh
helmctl --db "$DB" loop add --mode monitor --project "$PROJECT" --agent "$AGENT" \
  --title "Watch CI" --goal "Report failing runs and new regressions with links" \
  --hours 24 --github "$REPO"
helmctl --db "$DB" loop tick --monitors-only
helmctl --db "$DB" loop list
helmctl --db "$DB" loop history --id "$ID"
```

Use `loop run`, `loop pause` or `loop resume` with the same ID. Omit `--hours` for manual runs. For Improve, use `--mode improve` and optionally `--suite swift|python|npm`. Python runs unittest discovery from the project root and separately in `tests/` when it is not a package. Empty suites require review. The CLI scheduler only checks existing schedules. It does not install a background service.

## Continuous goals

Choose **Continuous** in the Mac automation editor, select a schedule and a host suite, and specify a measurable end condition. The CLI equivalent is `loop add --mode continuous --hours 1 --suite python` with the same project, agent, title and goal flags as Monitor.

- The first cycle starts at committed HEAD. A private clone excludes uncommitted work. Later cycles use the local `helm/goal-<lowercase UUID>` branch. Keep that branch out of interactive worktrees. Changes on other branches do not automatically enter the goal.
- One cycle can make one change. Helm runs the selected suite and a separate read-only review against a fresh checkout of the candidate commit. Rejections go back to the writer for up to three attempts. Only a passing result can advance the goal branch, and a competing update stops integration.
- On a later cycle the planner can report the goal met. The suite must then pass before the schedule stops. A blocker, crash or failed check pauses writing. Inspect History before resuming. Two independent projects can run concurrently on one hub. Host tests run as the user. Use trusted repositories only. A clone is file isolation, not a security boundary.
- To prepare a local source candidate, use `helmctl --db "$DB" loop candidate --id "$ID" --commit "$SHA" --out source.zip`. Use the full reviewed commit from History. Helm verifies the tip, retests it, exports a source ZIP and reports its SHA-256. No checkout, push, signing or deployment is performed on the primary branch.

### Write a continuous goal on a second Mac

In **Machines**, add a Mac and run its copied `helmctl node join` command on the writer. Both Macs need this version of Helm, Git and a signed-in Codex CLI. Keep the node running. The private Serve origin requires the same Tailscale owner identity as the reader and a separate machine pairing. The Python runner handles ordinary sessions only.

In **Automations → Continuous → Writer**, choose a paired Mac or keep **This Mac**. Select the test suite on the hub. The CLI can list eligible Macs and assign one when creating a goal.

```sh
helmctl --db "$DB" loop writers
helmctl --db "$DB" loop add --project "$PROJECT" --agent "$AGENT" \
  --title "Recover dropped telemetry" --goal "Fix reconnects and verify delivery" \
  --mode continuous --machine "$WRITER_ID" --hours 4 --suite swift
```

For unattended pairing, `node join` accepts `--code-file <path>` in place of `--code`. Keep that file private and remove it after pairing. Use `--config <file>` to store this pairing separately from the desktop client. To reconnect, repeat the command with the same hub and config and omit the code.

- The hub sends a shallow Git pack containing the selected commit and its tracked tree. The worker has a temporary checkout. It needs no existing clone. Uncommitted edits and earlier history stay on the hub. Committed secrets travel with the tree. Use trusted repositories and devices. Submodule contents and external LFS objects are outside this transfer.
- The worker returns a binary-capable diff and tree ID. The hub checks the base and reconstructed tree, runs the suite and an independent review on the candidate, then advances only the local goal branch. The first update checks the source HEAD atomically. Later updates check the previous goal tip.
- Transfers support SHA-1 repositories, a 32 MiB compressed pack and a 2 MiB patch. A lost claim expires after 60 seconds without progress. Helm gives the same Mac up to two more claims with new IDs and discards late replies. An unclaimed request times out after two minutes. A failed run pauses the goal. Inspect History and resume after the writer reconnects. Helm never silently switches a pinned writer.

## Private artifacts

**Review brief** creates a report from a project. Goal reports automatically get a stable link and section discussions. Questions and ordinary feedback get a document-only Codex reply under the original note. The service resumes unanswered notes after a restart. On a goal’s own report the latest six feedback notes also inform its next run.

**Send & run** appears on an enabled Monitor’s report or a brief published with `--monitor <monitor-id>`. It sends the note to that read-only monitor immediately and displays the run status and result in the thread. A previous comment can start one review using **Run read-only review**. The regular deadline stays in place. A busy project refuses a new review and keeps the draft. Reader actions cannot start a writer, resume a paused goal or deploy a change. The timestamp on each note links to its thread.

For a private service, use a new, unused HTTPS port on the hub’s Tailscale Serve configuration. The service expects a trusted local proxy providing the Tailscale user login. It rejects missing or different identities. Tagged clients without a user identity cannot open the reader. Keep the backend on loopback and restrict local access to trusted users.

```sh
export HELM_ARTIFACT_ORIGIN=https://your-mac.your-tailnet.ts.net:8448
helmctl --db "$DB" artifact serve --port 17428
# In another terminal
tailscale serve --bg --https=8448 http://127.0.0.1:17428
```

Use the same origin and DB in the Mac app. This mode skips automatic fleet discovery at startup. For background services set `HELM_ARTIFACT_OWNER` to the owner’s exact Tailscale login if the desktop CLI is unavailable. For iOS use the same origin plus a phone pairing code. Paired phones can inspect goals, open artifacts and schedule an existing Monitor for the next tick, pause or resume it. They cannot edit prompts or start continuous writes.

Publish a Markdown file with a top-level title and second-level section headings. For stable custom anchors use JSON with title, subtitle, kind (brief, report or patch) and sections containing id, title, body and optional code. Documents are limited to 512 KB. Reuse the ID to add a revision. Previous revisions and comments persist in the private database.

```sh
helmctl --db "$DB" artifact publish --file review.md
# Include --monitor on each revision that should offer a review.
helmctl --db "$DB" artifact publish --file overview.md --monitor "$MONITOR_ID"
helmctl --db "$DB" artifact list
helmctl --db "$DB" artifact show --id "$ID" --version 1
```

## Browser actions

Run ordered steps in a fresh headless browser. Use `helmctl browser act --help` for the full action list. Screenshots and OCR come from the final state. The browser uses a disposable profile.

```sh
helmctl browser act --url "$FORM" \
  --step '{"action":"type","selector":"#comment","text":"Check the latest build"}' \
  --step '{"action":"click","selector":"#save"}' \
  --step '{"action":"wait","text":"Saved"}' --screenshot-out result.png
```

## Machines and Helm Remote · development build

- **Pair each client.** Open **Machines → Add Machine** on the hub. New connections require a one-time code, including the web console. Use **iPhone** for phone codes. Remove any old devices you no longer trust. Existing pairings remain valid until removed. Update both ends together and back up the database before opening this build. It migrates to schema 9.
- **Run remote sessions.** Mac nodes expect `~/Code/<project-folder>`. Re-pair older nodes that advertised a different root. For Python runners pass the parent of your project folders via `--workspace`. A requested machine must offer the chosen CLI and folder. Helm does not copy files, synchronize Git revisions or merge work between machines. Use the same branch and revision before handing off.
- **Reconnect.** After first pairing, `helmctl node join --hub <same-url>` reuses the local credential. The Mac app and CLI share `~/.helm-client.json`. Run one runner per pairing. Keep the hub private and restrict network access to trusted devices.
- **Use an iPhone.** Generate the Xcode project and run the HelmRemote scheme on iOS 18 or later. A device build requires signing. Connect both devices to the same tailnet. Direct a private Tailscale Serve HTTPS origin to the running hub, normally port 7420. Enter the origin such as `https://mac.tailnet.ts.net` and the iPhone pairing code. The app stores its credential in Keychain. For a disconnected preview, use the Debug launch argument `--demo`.
- **Pair another Mac.** Open **Automations → +** and enter that Mac’s private origin and iPhone code. The tab combines scheduled goals from paired Macs by project. Tap an automation to see its latest result, recent runs and available controls. Switch the task dashboard under **Tasks → … → Switch Mac**.
- **Unblock a project.** Open the blocked task to inspect its prerequisites. When the hub offers **Retry and resume**, check which cancelled or failed prerequisites it will retry. Confirming resumes the project, including other ready work. Helm waits for dependencies and refuses outdated requests. An open hold still requires a separate decision. Use the Debug arguments `--demo --blocked` for a disconnected preview.
- **Resolve a hold.** The phone shows project names, task details, evidence, active work and decisions across the hub. Confirm approval, retry or abort after inspecting the impact. A decision can restart held checklist work. Disconnect forgets the local token. Remove the device in Machines to revoke access on the hub. Phone clients can control existing monitors. They cannot launch arbitrary jobs or act as compute nodes.

## Install

Download the latest published Apple Silicon installer from [GitHub Releases](https://github.com/sushilk1991/helm/releases/latest) and drag Helm into Applications. Helm requires macOS 15 or later. Apple Foundation Models requires macOS 26 or later and a supported Mac. The v0.6.4 installer is named `Helm-0.6.4-arm64.dmg`.

For the command line, download `helmctl-0.6.4-arm64.zip` and its `.sha256` file from the same release. From the download folder, run the following commands and make sure `~/.local/bin` is on your PATH.

```sh
shasum -a 256 -c helmctl-0.6.4-arm64.zip.sha256
ditto -x -k helmctl-0.6.4-arm64.zip .
mkdir -p "$HOME/.local/bin"
install -m 755 helm-release/helmctl "$HOME/.local/bin/helmctl"
```

Helm Remote for iPhone is available as an Xcode target in this release. Sign it with your own development team. The downloads above are for macOS.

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
