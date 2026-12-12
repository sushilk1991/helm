import Foundation

extension HelmHubServer {

    // MARK: - Multi-Client Synced Control Plane Routes

    /// Placeholder substituted for every credential in client-facing payloads. Clients that echo it
    /// back (e.g. re-saving a webhook routine) get the stored secret preserved server-side.
    public static let redactedSecretPlaceholder = "[redacted]"

    /// A client is authorized only when its bearer matches a remote machine that completed explicit
    /// code pairing. Machines still in `.pairing` hold an issued-but-undelivered token, and the local
    /// Hub row's token is never handed out, so neither may drive the client API.
    internal func authenticatePairedClient(_ req: HTTPRequest) async -> MachineNode? {
        guard let token = req.bearerToken, !token.isEmpty,
              let machine = try? await database.fetchMachineByToken(token),
              machine.role == .remote,
              machine.status != .pairing else {
            return nil
        }
        return machine
    }

    internal func handleClientSyncRoute(_ req: HTTPRequest, path: String) async -> HTTPResponse {
        // Retired: it minted a machine + bearer for any unauthenticated caller that could reach the port.
        if path == "/api/v1/machines/join-tailnet" {
            return .json(410, [
                "error": "Quick join was retired. Pair this device with a pairing code from the Hub's Machines view.",
            ])
        }

        guard let client = await authenticatePairedClient(req) else {
            return .json(401, ["error": "Paired device token required. Pair this device with a pairing code first."])
        }

        // Goals are read-only summaries plus idempotent Monitor controls, so phones may use them too.
        if path == "/api/v1/client/goals" || path.hasPrefix("/api/v1/client/goals/") {
            return await handleClientGoalsRoute(req, path: path)
        }

        if req.method == "POST", path.hasPrefix("/api/v1/client/projects/"), path.hasSuffix("/recover") {
            let parts = path.split(separator: "/")
            guard parts.count == 6, let id = UUID(uuidString: String(parts[4])),
                  let revision = req.jsonObject?["revision"] as? String else {
                return .json(400, ["error": "Missing project or recovery revision."])
            }
            guard let recover = delegate?.onClientRecover else {
                return .json(503, ["error": "Recovery unavailable."])
            }
            do {
                guard try await recover(id, revision) else {
                    return .json(409, ["error": "The project changed. Refresh before resuming."])
                }
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": "Could not resume the project."])
            }
        }

        let isDecision = req.method == "POST" && path.hasPrefix("/api/v1/client/exceptions/") && path.hasSuffix("/resolve")
        if client.osName == "iOS", path != "/api/v1/client/snapshot", !isDecision {
            return .json(403, ["error": "This action is unavailable on a phone."])
        }

        if req.method == "GET", path == "/api/v1/client/snapshot" {
            guard let delegate, let provider = delegate.onClientSnapshot,
                  let data = await provider() else {
                return .json(503, ["error": "Client snapshot unavailable."])
            }
            // Fail closed: if the snapshot cannot be decoded for redaction, send nothing.
            guard let redacted = Self.redactedClientSnapshot(data, phoneOnly: client.osName == "iOS") else {
                return .json(503, ["error": "Client snapshot unavailable."])
            }
            return .jsonData(200, redacted)
        }

        if req.method == "POST", path == "/api/v1/client/chat/send" {
            guard let body = req.jsonObject,
                  let pidStr = body["project_id"] as? String,
                  let projectID = UUID(uuidString: pidStr),
                  let content = (body["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !content.isEmpty else {
                return .json(400, ["error": "Required fields: 'project_id' and 'content'."])
            }
            let channelRaw = (body["channel"] as? String) ?? "crew"
            let machineID = (body["machine_id"] as? String).flatMap(UUID.init(uuidString:))
            guard let delegate, let handler = delegate.onClientSendChat else {
                return .json(503, ["error": "Chat dispatch unavailable."])
            }
            do {
                let res = try await handler(projectID, channelRaw, content, machineID)
                return .json(200, res)
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path == "/api/v1/client/tasks/reroute" {
            guard let body = req.jsonObject,
                  let pidStr = body["project_id"] as? String,
                  let projectID = UUID(uuidString: pidStr) else {
                return .json(400, ["error": "Required field: 'project_id'."])
            }
            let taskID = (body["task_id"] as? String).flatMap(UUID.init(uuidString:))
            let targetMachineID = (body["machine_id"] as? String).flatMap(UUID.init(uuidString:))
            let promptOverride = body["prompt"] as? String
            let channelRaw = body["channel"] as? String
            let agentID = (body["agent_id"] as? String).flatMap(UUID.init(uuidString:))
            guard let delegate, let handler = delegate.onClientRerouteTask else {
                return .json(503, ["error": "Task reroute unavailable."])
            }
            do {
                let res = try await handler(projectID, taskID, targetMachineID, promptOverride, channelRaw, agentID)
                return .json(200, res)
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if isDecision {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let exID = UUID(uuidString: parts[4]) else {
                return .json(400, ["error": "Invalid exception ID."])
            }
            let body = req.jsonObject ?? [:]
            guard let action = body["action"] as? String,
                  ["approve", "redirect", "retry", "abort"].contains(action) else {
                return .json(400, ["error": "Explicit resolution required."])
            }
            let note = body["note"] as? String
            guard let delegate, let handler = delegate.onClientResolveException else {
                return .json(503, ["error": "Exception resolution unavailable."])
            }
            do {
                try await handler(exID, action, note)
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path.hasPrefix("/api/v1/client/agents/"), path.hasSuffix("/machine") {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let agentID = UUID(uuidString: parts[4]) else {
                return .json(400, ["error": "Invalid agent ID."])
            }
            let body = req.jsonObject ?? [:]
            let machineID = (body["machine_id"] as? String).flatMap(UUID.init(uuidString:))
            guard let delegate, let handler = delegate.onClientSetAgentMachine else {
                return .json(503, ["error": "Agent update unavailable."])
            }
            do {
                try await handler(agentID, machineID)
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path.hasPrefix("/api/v1/client/tasks/"), path.hasSuffix("/cancel") {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let taskID = UUID(uuidString: parts[4]) else {
                return .json(400, ["error": "Invalid task ID."])
            }
            guard let delegate, let handler = delegate.onClientCancelTask else {
                return .json(503, ["error": "Task cancel unavailable."])
            }
            do {
                try await handler(taskID)
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path == "/api/v1/client/memory/add" {
            guard let body = req.jsonObject,
                  let pidStr = body["project_id"] as? String,
                  let projectID = UUID(uuidString: pidStr),
                  let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let content = (body["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, !content.isEmpty else {
                return .json(400, ["error": "Required fields: 'project_id', 'title', 'content'."])
            }
            let isRule = (body["is_rule"] as? Bool) ?? false
            guard let delegate, let handler = delegate.onClientAddMemoryNote else {
                return .json(503, ["error": "Memory write unavailable."])
            }
            do {
                try await handler(projectID, title, content, isRule)
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path == "/api/v1/client/routines/save" {
            guard let delegate, let handler = delegate.onClientSaveRoutine else {
                return .json(503, ["error": "Routine save unavailable."])
            }
            do {
                let body = await restoringRedactedRoutineSecrets(req.body)
                let data = try await handler(body)
                return .jsonData(200, data)
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path.hasPrefix("/api/v1/client/routines/"), path.hasSuffix("/delete") {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let rid = UUID(uuidString: parts[4]) else {
                return .json(400, ["error": "Invalid routine ID."])
            }
            guard let delegate, let handler = delegate.onClientDeleteRoutine else {
                return .json(503, ["error": "Routine delete unavailable."])
            }
            do {
                try await handler(rid)
                return .json(200, ["ok": true])
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        if req.method == "POST", path.hasPrefix("/api/v1/client/routines/"), path.hasSuffix("/run") {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 6, let rid = UUID(uuidString: parts[4]) else {
                return .json(400, ["error": "Invalid routine ID."])
            }
            guard let delegate, let handler = delegate.onClientRunRoutine else {
                return .json(503, ["error": "Routine run unavailable."])
            }
            do {
                let data = try await handler(rid)
                return .jsonData(200, data)
            } catch {
                return .json(500, ["error": error.localizedDescription])
            }
        }

        return .json(404, ["error": "Not found: \(path)"])
    }

    // MARK: - Credential Redaction

    /// Re-encodes a client snapshot with machine bearer tokens, pairing codes and routine webhook
    /// tokens replaced by `redactedSecretPlaceholder`. Returns nil when the payload is not a
    /// decodable `RemoteFleetSnapshot`, so callers never fall back to the unredacted bytes.
    internal static func redactedClientSnapshot(_ data: Data, phoneOnly: Bool = false) -> Data? {
        guard let snap = try? HelmJSON.makeDecoder().decode(RemoteFleetSnapshot.self, from: data) else {
            return nil
        }
        if phoneOnly {
            struct Monitoring: Encodable {
                struct ProjectSummary: Encodable {
                    let id: UUID
                    let name: String
                    let recovery: ProjectRecovery?
                }
                let hubName: String
                let generatedAt: Date
                let projects: [ProjectSummary]
                let tasksByProject: [String: [DelegatedTask]]
                let openExceptionsByProject: [String: [ExceptionAlert]]
                let liveActivities: [LiveDispatchActivity]
            }
            return try? HelmJSON.makeEncoder().encode(Monitoring(
                hubName: snap.hubName, generatedAt: snap.generatedAt,
                projects: snap.projects.map { project in
                    let key = project.id.uuidString
                    let plan = ProjectRecovery(project, tasks: snap.tasksByProject[key] ?? [],
                                               holds: snap.openExceptionsByProject[key] ?? [])
                    return .init(id: project.id, name: project.name, recovery: plan)
                },
                tasksByProject: snap.tasksByProject, openExceptionsByProject: snap.openExceptionsByProject,
                liveActivities: snap.liveActivities))
        }
        let placeholder = redactedSecretPlaceholder
        let machines = snap.machines.map { machine -> MachineNode in
            var m = machine
            m.authToken = placeholder
            m.pairingCode = placeholder
            return m
        }
        let routines = snap.routinesByProject.mapValues { list in
            list.map { routine -> ProjectRoutine in
                var r = routine
                if let token = r.webhookToken, !token.isEmpty { r.webhookToken = placeholder }
                return r
            }
        }
        let redacted = RemoteFleetSnapshot(
            hubName: snap.hubName,
            hubURL: snap.hubURL,
            version: snap.version,
            generatedAt: snap.generatedAt,
            machines: machines,
            projects: snap.projects,
            agentsByProject: snap.agentsByProject,
            tasksByProject: snap.tasksByProject,
            chatMessagesByProject: snap.chatMessagesByProject,
            workFeedByProject: snap.workFeedByProject,
            workLedgerByProject: snap.workLedgerByProject,
            mailByProject: snap.mailByProject,
            openExceptionsByProject: snap.openExceptionsByProject,
            routinesByProject: routines,
            sharedStateByProject: snap.sharedStateByProject,
            liveActivities: snap.liveActivities
        )
        return try? HelmJSON.makeEncoder().encode(redacted)
    }

    /// A client that edits a routine it received from a redacted snapshot echoes the placeholder
    /// back; swap in the stored token so saving never rotates or stores the literal placeholder.
    private func restoringRedactedRoutineSecrets(_ body: Data) async -> Data {
        guard var routine = try? HelmJSON.makeDecoder().decode(ProjectRoutine.self, from: body),
              routine.webhookToken == Self.redactedSecretPlaceholder else {
            return body
        }
        let stored = try? await database.fetchRoutine(id: routine.id)
        routine.webhookToken = stored?.webhookToken
        return (try? HelmJSON.makeEncoder().encode(routine)) ?? body
    }

    // MARK: - Embedded Single-View Web Console (Accessible From Any Machine/Browser on Tailscale)

    public static let embeddedWebDashboardHTML: String = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Helm · Unified Fleet Control</title>
<style>
  :root {
    --bg: #0f1115; --panel: #161920; --well: #1d212a; --line: #282e3a;
    --ink: #eef1f6; --muted: #9aa3b2; --accent: #5b8cff; --accent-soft: rgba(91,140,255,0.14);
    --ok: #38c976; --warn: #f5a524; --err: #f25f5c;
  }
  @media (prefers-color-scheme: light) {
    :root {
      --bg: #f6f7f9; --panel: #ffffff; --well: #eef0f4; --line: #dfe3eb;
      --ink: #141820; --muted: #5c6575; --accent: #2c64f6; --accent-soft: rgba(44,100,246,0.1);
      --ok: #1a9c54; --warn: #c77b06; --err: #d13836;
    }
  }
  * { box-sizing: border-box; }
  [hidden] { display: none !important; }
  body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; background: var(--bg); color: var(--ink); display: flex; height: 100vh; overflow: hidden; }
  aside { width: 255px; background: var(--panel); border-right: 1px solid var(--line); display: flex; flex-direction: column; padding: 14px; gap: 14px; overflow-y: auto; }
  main { flex: 1; display: flex; flex-direction: column; min-width: 0; }
  header { padding: 12px 18px; border-bottom: 1px solid var(--line); background: var(--panel); display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
  .brand { font-weight: 700; font-size: 15px; display: flex; align-items: center; gap: 8px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--ok); display: inline-block; }
  .dot.off { background: var(--muted); opacity: 0.4; }
  .section-title { font-size: 11px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.05em; color: var(--muted); margin-bottom: 6px; }
  .item { padding: 8px 10px; border-radius: 8px; cursor: pointer; font-size: 13px; display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .item:hover { background: var(--well); }
  .item.active { background: var(--accent-soft); color: var(--accent); font-weight: 600; }
  .machine-card { padding: 8px 10px; border-radius: 8px; background: var(--well); border: 1px solid var(--line); font-size: 12px; margin-bottom: 6px; }
  .machine-meta { color: var(--muted); font-size: 11px; margin-top: 3px; }
  .feed { flex: 1; overflow-y: auto; padding: 18px 24px; display: flex; flex-direction: column; gap: 14px; max-width: 860px; width: 100%; margin: 0 auto; }
  .msg { display: flex; flex-direction: column; gap: 6px; }
  .msg.user { align-items: flex-end; }
  .bubble { padding: 11px 14px; border-radius: 14px; line-height: 1.5; font-size: 14px; white-space: pre-wrap; word-break: break-word; max-width: 88%; }
  .msg.user .bubble { background: var(--accent-soft); border: 1px solid rgba(91,140,255,0.28); }
  .msg.agent .bubble { background: var(--panel); border: 1px solid var(--line); max-width: 100%; }
  .meta-row { display: flex; align-items: center; gap: 8px; font-size: 12px; color: var(--muted); flex-wrap: wrap; }
  .pill { display: inline-flex; align-items: center; gap: 5px; padding: 2px 8px; border-radius: 999px; background: var(--well); border: 1px solid var(--line); font-size: 11px; color: var(--ink); }
  .pill.live { border-color: var(--ok); color: var(--ok); }
  .live-card { padding: 12px 14px; border-radius: 12px; background: var(--panel); border: 1px solid var(--ok); display: flex; flex-direction: column; gap: 6px; }
  .composer { border-top: 1px solid var(--line); background: var(--panel); padding: 12px 20px; }
  .composer-inner { max-width: 860px; margin: 0 auto; display: flex; gap: 8px; align-items: flex-end; }
  textarea { flex: 1; resize: none; border-radius: 10px; border: 1px solid var(--line); background: var(--well); color: var(--ink); padding: 10px 12px; font: inherit; font-size: 14px; min-height: 42px; max-height: 140px; }
  select, button { border-radius: 8px; border: 1px solid var(--line); background: var(--well); color: var(--ink); padding: 8px 10px; font: inherit; font-size: 12px; cursor: pointer; }
  button.primary { background: var(--accent); color: #fff; border-color: var(--accent); font-weight: 600; }
  .alert-bar { background: rgba(245,165,36,0.14); border-bottom: 1px solid rgba(245,165,36,0.35); padding: 10px 18px; display: flex; align-items: center; justify-content: space-between; gap: 10px; font-size: 13px; }
  @media (max-width: 720px) { aside { display: none; } }
</style>
</head>
<body>
  <aside>
    <div class="brand"><span class="dot"></span> <span id="hubName">Helm Fleet</span></div>
    <div>
      <div class="section-title">Projects</div>
      <div id="projectsList"></div>
    </div>
    <div>
      <div class="section-title">Channels</div>
      <div id="channelsList"></div>
    </div>
    <div>
      <div class="section-title">Machines</div>
      <div id="machinesList"></div>
    </div>
  </aside>
  <main>
    <header>
      <strong id="headerTitle">Helm</strong>
      <span id="fleetSummary" class="pill">Connecting…</span>
      <span style="flex:1"></span>
      <span id="syncStatus" style="font-size:11px;color:var(--muted)">Live sync</span>
    </header>
    <form id="lockBar" class="alert-bar" hidden>
      <label for="pairCode">This browser isn't paired. Create a machine in the Hub's Machines view and enter its pairing code.</label>
      <div style="display:flex;gap:6px">
        <input id="pairCode" autocomplete="one-time-code" placeholder="ABCD-EFGH" style="border-radius:8px;border:1px solid var(--line);background:var(--well);color:var(--ink);padding:8px 10px;font:inherit;font-size:12px" />
        <button class="primary" type="submit">Pair</button>
      </div>
    </form>
    <div id="alertsHost"></div>
    <div class="feed" id="chatFeed"></div>
    <div class="composer">
      <div class="composer-inner">
        <select id="machineSelect" title="Execution target"></select>
        <textarea id="promptInput" rows="1" placeholder="Ask your team anything… (Smart Auto picks the best machine)"></textarea>
        <button class="primary" id="sendBtn">Send</button>
      </div>
    </div>
  </main>
<script>
let snap = null;
let selectedProjectID = null;
let selectedChannel = "crew";
const TOKEN_KEY = "helm.hub.deviceToken";

// Every /api/v1/client call needs a paired-device bearer. The token lives in this origin's
// localStorage only; a 401 clears it and shows the pairing form.
function deviceToken() { return localStorage.getItem(TOKEN_KEY) || ""; }

async function api(path, opts = {}) {
  const headers = Object.assign({ "Authorization": "Bearer " + deviceToken() }, opts.headers || {});
  const r = await fetch(path, Object.assign({}, opts, { headers }));
  if (r.status === 401) { localStorage.removeItem(TOKEN_KEY); showLock(true); }
  return r;
}

function showLock(locked) {
  document.getElementById("lockBar").hidden = !locked;
  if (locked) document.getElementById("syncStatus").textContent = "Not paired";
}

async function pairBrowser(e) {
  e.preventDefault();
  const code = document.getElementById("pairCode").value.trim();
  if (!code) return;
  const r = await fetch("/api/v1/machines/pair", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ code, name: "Web console", os: "Web", harnesses: [], capabilities: [] })
  });
  const res = await r.json().catch(() => ({}));
  if (!r.ok || !res.auth_token) {
    document.getElementById("syncStatus").textContent = res.error || "Pairing failed";
    return;
  }
  localStorage.setItem(TOKEN_KEY, res.auth_token);
  document.getElementById("pairCode").value = "";
  showLock(false);
  fetchSnap();
}

function esc(s) {
  return String(s || "").replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
}

function machineLoad(m) {
  const cap = (m.capabilities || []).find(c => c.startsWith("telemetry:"));
  if (!cap) return m.status;
  try {
    const t = JSON.parse(atob(cap.slice(10)));
    const st = t.activeDispatchCount > 0 ? `${t.activeDispatchCount} active` : "idle";
    return `${st} · ${t.cpuLoadPercent}% CPU · ${Math.round(t.freeMemoryGB)} GB free`;
  } catch { return m.status; }
}

async function fetchSnap() {
  try {
    if (!deviceToken()) { showLock(true); return; }
    const r = await api("/api/v1/client/snapshot");
    if (!r.ok) return;
    showLock(false);
    snap = await r.json();
    if (!selectedProjectID && snap.projects.length) selectedProjectID = snap.projects[0].id;
    render();
    document.getElementById("syncStatus").textContent = "Synced " + new Date().toLocaleTimeString();
  } catch (e) {
    document.getElementById("syncStatus").textContent = "Reconnecting…";
  }
}

function render() {
  if (!snap) return;
  document.getElementById("hubName").textContent = snap.hubName || "Helm Fleet";
  const online = (snap.machines || []).filter(m => m.status === "online");
  const running = (snap.liveActivities || []).filter(a => a.isRunning);
  document.getElementById("fleetSummary").textContent = `${online.length} machine${online.length===1?"":"s"} online · ${running.length} active`;

  const pEl = document.getElementById("projectsList");
  pEl.innerHTML = (snap.projects || []).map(p =>
    `<div class="item ${p.id===selectedProjectID?"active":""}" onclick="selectProject('${p.id}')">${esc(p.name)}</div>`
  ).join("");

  const agents = (snap.agentsByProject || {})[selectedProjectID] || [];
  const cEl = document.getElementById("channelsList");
  cEl.innerHTML = `<div class="item ${selectedChannel==="crew"?"active":""}" onclick="selectChannel('crew')"># Team Chat</div>` +
    agents.map(a => `<div class="item ${selectedChannel==="direct:"+a.id?"active":""}" onclick="selectChannel('direct:${a.id}')">@ ${esc(a.name)}</div>`).join("");

  const mEl = document.getElementById("machinesList");
  mEl.innerHTML = (snap.machines || []).map(m => `
    <div class="machine-card">
      <div><span class="dot ${m.status==="online"?"":"off"}"></span> <strong>${esc(m.name)}</strong></div>
      <div class="machine-meta">${esc(machineLoad(m))}</div>
      <div class="machine-meta">${esc((m.harnesses || []).join(", "))}</div>
    </div>`).join("");

  const sel = document.getElementById("machineSelect");
  const curVal = sel.value;
  sel.innerHTML = `<option value="">Auto (Smart)</option>` + online.map(m =>
    `<option value="${m.id}">${esc(m.name)} (${esc(machineLoad(m))})</option>`
  ).join("");
  if (curVal) sel.value = curVal;

  const proj = (snap.projects || []).find(p => p.id === selectedProjectID);
  document.getElementById("headerTitle").textContent = proj ? `${proj.name} · ${selectedChannel==="crew"?"Team Chat":(agents.find(a=>"direct:"+a.id===selectedChannel)?.name||"Direct")}` : "Helm";

  const alerts = (snap.openExceptionsByProject || {})[selectedProjectID] || [];
  document.getElementById("alertsHost").innerHTML = alerts.slice(0,2).map(a => `
    <div class="alert-bar">
      <div><strong>${esc(a.title)}</strong> — ${esc(a.summary)}</div>
      <div style="display:flex;gap:6px">
        <button onclick="resolveAlert('${a.id}','retry')">Retry</button>
        <button onclick="resolveAlert('${a.id}','abort')">Abort</button>
      </div>
    </div>`).join("");

  const msgs = ((snap.chatMessagesByProject || {})[selectedProjectID] || []).filter(m => {
    if (selectedChannel === "crew") return m.channelKind && m.channelKind.crew !== undefined || m.channelKind === "crew";
    const aid = selectedChannel.replace("direct:", "");
    return m.channelKind && m.channelKind.direct && m.channelKind.direct.agentID === aid;
  });
  const ledger = (snap.workLedgerByProject || {})[selectedProjectID] || [];
  const liveForProj = running.filter(a => a.projectID === selectedProjectID);

  const feed = document.getElementById("chatFeed");
  const atBottom = feed.scrollHeight - feed.scrollTop - feed.clientHeight < 80;
  let html = msgs.map(m => {
    const isUser = m.senderKind === "user";
    const led = m.relatedTaskID ? ledger.find(l => l.taskID === m.relatedTaskID) : null;
    const machineOpts = online.map(mc => `<option value="${mc.id}">Run on ${esc(mc.name)}</option>`).join("");
    const footer = (!isUser && led) ? `
      <div class="meta-row">
        <span class="pill">Ran on ${esc(led.machineName)}</span>
        <select onchange="if(this.value){rerouteTask('${m.relatedTaskID}', this.value); this.value='';}">
          <option value="">Run on different machine…</option>
          ${machineOpts}
        </select>
      </div>` : "";
    return `<div class="msg ${isUser?"user":"agent"}">
      <div class="meta-row"><strong>${esc(m.senderName)}</strong></div>
      <div class="bubble">${esc(m.content)}</div>
      ${footer}
    </div>`;
  }).join("");

  html += liveForProj.map(a => {
    const machineOpts = online.filter(mc => mc.id !== a.machineID).map(mc => `<option value="${mc.id}">Move to ${esc(mc.name)}</option>`).join("");
    return `<div class="live-card">
      <div class="meta-row">
        <span class="pill live">● Running on ${esc(a.machineName)}</span>
        <span class="pill">${esc(a.backendName)}</span>
        <span class="pill">${esc(a.placementReason)}</span>
        <span style="flex:1"></span>
        ${machineOpts ? `<select onchange="if(this.value){rerouteTask('${a.taskID||""}', this.value); this.value='';}"><option value="">Switch machine…</option>${machineOpts}</select>` : ""}
      </div>
      <div style="font-size:13px"><strong>${esc(a.agentName)}:</strong> ${esc(a.latestStep)}</div>
    </div>`;
  }).join("");

  feed.innerHTML = html || `<div style="color:var(--muted);text-align:center;margin-top:40px">No messages yet. Send a task below and Helm will automatically place it on the best machine.</div>`;
  if (atBottom) feed.scrollTop = feed.scrollHeight;
}

function selectProject(id) { selectedProjectID = id; selectedChannel = "crew"; render(); }
function selectChannel(ch) { selectedChannel = ch; render(); }

async function sendPrompt() {
  const inp = document.getElementById("promptInput");
  const content = inp.value.trim();
  if (!content || !selectedProjectID) return;
  const machineID = document.getElementById("machineSelect").value || null;
  inp.value = "";
  await api("/api/v1/client/chat/send", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ project_id: selectedProjectID, channel: selectedChannel, content, machine_id: machineID })
  });
  setTimeout(fetchSnap, 300);
}

async function rerouteTask(taskID, machineID) {
  if (!selectedProjectID || !machineID) return;
  await api("/api/v1/client/tasks/reroute", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ project_id: selectedProjectID, task_id: taskID || null, machine_id: machineID, channel: selectedChannel })
  });
  setTimeout(fetchSnap, 300);
}

async function resolveAlert(id, action) {
  await api(`/api/v1/client/exceptions/${id}/resolve`, {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ action })
  });
  setTimeout(fetchSnap, 300);
}

document.getElementById("sendBtn").onclick = sendPrompt;
document.getElementById("lockBar").addEventListener("submit", pairBrowser);
document.getElementById("promptInput").addEventListener("keydown", e => {
  if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); sendPrompt(); }
});
fetchSnap();
setInterval(fetchSnap, 1800);
</script>
</body>
</html>
"""#
}
