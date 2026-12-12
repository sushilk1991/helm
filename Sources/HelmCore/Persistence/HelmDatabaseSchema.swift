import Foundation

public enum HelmDatabaseSchema {
    public static let currentVersion: Int32 = 10

    public static let migrationV10SQL = """
    ALTER TABLE project_routines ADD COLUMN chat_action TEXT;
    """

    public static let migrationV9SQL = """
    CREATE TABLE review_documents (
        id TEXT NOT NULL, version INTEGER NOT NULL, payload TEXT NOT NULL,
        routine_id TEXT REFERENCES project_routines(id) ON DELETE CASCADE,
        PRIMARY KEY(id, version)
    );
    CREATE TABLE review_messages (
        id TEXT PRIMARY KEY, document_id TEXT NOT NULL, version INTEGER NOT NULL,
        payload TEXT NOT NULL,
        FOREIGN KEY(document_id, version) REFERENCES review_documents(id, version) ON DELETE CASCADE
    );
    CREATE INDEX review_thread ON review_messages(document_id, version);
    """

    public static let migrationV8SQL = """
    ALTER TABLE project_routines ADD COLUMN mode TEXT NOT NULL DEFAULT 'chat';
    ALTER TABLE project_routines ADD COLUMN github_repo TEXT;
    ALTER TABLE project_routines ADD COLUMN delivery_check TEXT;
    ALTER TABLE project_routines ADD COLUMN web_search INTEGER NOT NULL DEFAULT 0;
    CREATE INDEX idx_active_routines ON routine_runs(project_id) WHERE status = 'running';
    """

    public static let migrationV7SQL = """
    ALTER TABLE tasks ADD COLUMN delivery_check TEXT;
    """

    public static let migrationV6SQL: String = """
    ALTER TABLE agents ADD COLUMN preferred_machine_id TEXT;
    ALTER TABLE project_routines ADD COLUMN target_machine_id TEXT;
    ALTER TABLE project_routines ADD COLUMN trigger_kind TEXT NOT NULL DEFAULT 'schedule';
    ALTER TABLE project_routines ADD COLUMN webhook_token TEXT;
    ALTER TABLE project_routines ADD COLUMN is_bot INTEGER NOT NULL DEFAULT 0;

    CREATE TABLE IF NOT EXISTS provider_threads (
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        channel_key TEXT NOT NULL,
        agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        machine_id TEXT,
        backend_kind TEXT NOT NULL,
        native_session_id TEXT NOT NULL,
        last_synced_message_at REAL NOT NULL DEFAULT 0,
        last_synced_ledger_seq INTEGER NOT NULL DEFAULT 0,
        updated_at REAL NOT NULL,
        PRIMARY KEY (project_id, channel_key, agent_id)
    );

    CREATE TABLE IF NOT EXISTS work_ledger (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL UNIQUE,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        agent_name TEXT NOT NULL,
        machine_id TEXT,
        machine_name TEXT NOT NULL DEFAULT 'This Mac',
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        summary TEXT NOT NULL,
        touched_files_json TEXT NOT NULL DEFAULT '[]',
        branch_name TEXT,
        created_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_work_ledger_project_seq
        ON work_ledger(project_id, seq);

    CREATE TABLE IF NOT EXISTS agent_mailboxes (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        from_agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        from_agent_name TEXT NOT NULL,
        to_agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        to_agent_name TEXT NOT NULL,
        body TEXT NOT NULL,
        reply_to_id TEXT,
        status TEXT NOT NULL DEFAULT 'unread' CHECK (status IN ('unread','delivered','replied')),
        created_at REAL NOT NULL,
        delivered_at REAL
    );
    CREATE INDEX IF NOT EXISTS idx_mailboxes_target_status
        ON agent_mailboxes(project_id, to_agent_id, status, created_at);

    CREATE TABLE IF NOT EXISTS dispatch_outbox (
        id TEXT PRIMARY KEY,
        dispatch_id TEXT NOT NULL UNIQUE,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        machine_id TEXT,
        action TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','dispatched','completed','failed','fenced')),
        attempt INTEGER NOT NULL DEFAULT 1,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_outbox_machine_status
        ON dispatch_outbox(machine_id, status, created_at);

    CREATE TABLE IF NOT EXISTS machines (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        hostname TEXT NOT NULL,
        tailscale_ip TEXT,
        os_name TEXT NOT NULL DEFAULT 'macOS',
        role TEXT NOT NULL DEFAULT 'remote' CHECK (role IN ('local','remote')),
        pairing_code TEXT NOT NULL,
        auth_token TEXT NOT NULL UNIQUE,
        status TEXT NOT NULL DEFAULT 'pairing' CHECK (status IN ('online','offline','pairing')),
        capabilities_json TEXT NOT NULL DEFAULT '[]',
        harnesses_json TEXT NOT NULL DEFAULT '[]',
        default_workspace_root TEXT,
        active_task_summary TEXT,
        last_seen_at REAL,
        created_at REAL NOT NULL
    );
    """

    public static let migrationV5SQL: String = """
    ALTER TABLE chat_messages ADD COLUMN mentioned_agent_ids_json TEXT NOT NULL DEFAULT '[]';

    CREATE TABLE IF NOT EXISTS project_routines (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        title TEXT NOT NULL,
        prompt TEXT NOT NULL,
        target_agent_ids_json TEXT NOT NULL DEFAULT '[]',
        schedule_json TEXT NOT NULL,
        is_enabled INTEGER NOT NULL DEFAULT 1,
        last_run_at REAL,
        next_run_at REAL,
        last_run_status TEXT,
        last_run_summary TEXT,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_routines_project_next
        ON project_routines(project_id, next_run_at);

    CREATE TABLE IF NOT EXISTS routine_runs (
        id TEXT PRIMARY KEY,
        routine_id TEXT NOT NULL REFERENCES project_routines(id) ON DELETE CASCADE,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        started_at REAL NOT NULL,
        completed_at REAL,
        status TEXT NOT NULL DEFAULT 'running',
        summary TEXT NOT NULL DEFAULT '',
        receipt_relative_path TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_routine_runs_routine_started
        ON routine_runs(routine_id, started_at DESC);
    """

    public static let migrationV4SQL: String = """
    ALTER TABLE tasks ADD COLUMN task_kind TEXT NOT NULL DEFAULT 'goal';
    """

    public static let migrationV3SQL: String = """
    ALTER TABLE projects ADD COLUMN sandbox_trust_policy TEXT NOT NULL DEFAULT 'standardWorkspace';
    ALTER TABLE agents ADD COLUMN system_prompt TEXT NOT NULL DEFAULT '';

    CREATE TABLE IF NOT EXISTS chat_messages (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        channel_key TEXT NOT NULL,
        sender_kind TEXT NOT NULL CHECK (sender_kind IN ('user','agent','orchestrator','system')),
        sender_agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        sender_name TEXT NOT NULL,
        content TEXT NOT NULL,
        referenced_files_json TEXT NOT NULL DEFAULT '[]',
        related_task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        created_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_chat_messages_project_channel
        ON chat_messages(project_id, channel_key, created_at);

    CREATE TABLE IF NOT EXISTS agent_work_entries (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        agent_name TEXT NOT NULL,
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        task_title TEXT,
        step_number INTEGER NOT NULL DEFAULT 0,
        phase TEXT NOT NULL CHECK (phase IN ('planning','reasoning','toolCall','fileEdit','completed','failed')),
        summary TEXT NOT NULL,
        tool_name TEXT,
        tool_input_summary TEXT,
        tool_output_summary TEXT,
        touched_files_json TEXT NOT NULL DEFAULT '[]',
        artifact_paths_json TEXT NOT NULL DEFAULT '[]',
        created_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_work_entries_project_created
        ON agent_work_entries(project_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_work_entries_agent_created
        ON agent_work_entries(project_id, agent_id, created_at);
    """

    public static let migrationV2SQL: String = """
    ALTER TABLE agents ADD COLUMN personality TEXT NOT NULL DEFAULT 'pragmaticBuilder';
    ALTER TABLE agents ADD COLUMN personality_notes TEXT NOT NULL DEFAULT '';
    """

    public static let migrationV1SQL: String = """
    CREATE TABLE IF NOT EXISTS projects (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        goal TEXT NOT NULL,
        workspace_root TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('idle','running','paused','held','completed','failed')),
        budget_policy_json TEXT NOT NULL,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS agents (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        role TEXT NOT NULL,
        goal TEXT NOT NULL,
        capabilities_json TEXT NOT NULL,
        backend_kind TEXT NOT NULL,
        model_override TEXT,
        activity_state TEXT NOT NULL CHECK (activity_state IN ('idle','thinking','browsing','executing','waiting','exception','paused','completed')),
        character_seed_json TEXT NOT NULL,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        UNIQUE(project_id, name)
    );
    CREATE INDEX IF NOT EXISTS idx_agents_project ON agents(project_id);

    CREATE TABLE IF NOT EXISTS tasks (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        parent_task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        assigned_agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        created_by_agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        title TEXT NOT NULL,
        instructions TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('queued','running','blocked','needsHuman','done','failed','cancelled','outcomeUnknown')),
        waiting_on_json TEXT NOT NULL DEFAULT '[]',
        attempt_count INTEGER NOT NULL DEFAULT 0,
        max_attempts INTEGER NOT NULL DEFAULT 3,
        has_external_side_effect INTEGER NOT NULL DEFAULT 0,
        result_summary TEXT,
        error_summary TEXT,
        artifact_paths_json TEXT NOT NULL DEFAULT '[]',
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL,
        started_at REAL,
        completed_at REAL
    );
    CREATE INDEX IF NOT EXISTS idx_tasks_project_status ON tasks(project_id, status);

    CREATE TABLE IF NOT EXISTS shared_state (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        scope TEXT NOT NULL CHECK (scope IN ('agentPrivate','projectShared')),
        owner_agent_id TEXT REFERENCES agents(id) ON DELETE CASCADE,
        category TEXT NOT NULL CHECK (category IN ('rule','fact','decision','artifactRef','continuity','observation')),
        state_key TEXT NOT NULL,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        trust_level TEXT NOT NULL CHECK (trust_level IN ('untrustedData','agentGenerated','orchestratorVerified','humanAuthoritative')),
        provenance_json TEXT NOT NULL,
        content_sha256 TEXT NOT NULL,
        pinned INTEGER NOT NULL DEFAULT 0,
        access_count INTEGER NOT NULL DEFAULT 0,
        last_accessed_at REAL NOT NULL,
        supersedes_entry_id TEXT,
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_shared_state_lookup ON shared_state(project_id, scope, state_key);

    CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL UNIQUE,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        kind TEXT NOT NULL,
        summary TEXT NOT NULL,
        payload_json TEXT,
        trust_level TEXT NOT NULL CHECK (trust_level IN ('untrustedData','agentGenerated','orchestratorVerified','humanAuthoritative')),
        created_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_events_project_seq ON events(project_id, seq);

    CREATE TABLE IF NOT EXISTS exceptions (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        kind TEXT NOT NULL CHECK (kind IN ('stall','loop','drift','budget','humanDecision','coordinatorStalled','providerFailure')),
        severity TEXT NOT NULL CHECK (severity IN ('attention','critical')),
        status TEXT NOT NULL CHECK (status IN ('open','resolved','dismissed')),
        dedup_key TEXT NOT NULL,
        title TEXT NOT NULL,
        summary TEXT NOT NULL,
        diagnostic_summary TEXT NOT NULL,
        suggested_options_json TEXT NOT NULL DEFAULT '[]',
        evidence_json TEXT,
        resolution_json TEXT,
        created_at REAL NOT NULL,
        resolved_at REAL
    );
    CREATE INDEX IF NOT EXISTS idx_exceptions_project_status ON exceptions(project_id, status);

    CREATE TABLE IF NOT EXISTS artifacts (
        id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
        kind TEXT NOT NULL,
        relative_path TEXT NOT NULL,
        mime_type TEXT,
        byte_size INTEGER NOT NULL DEFAULT 0,
        sha256 TEXT NOT NULL,
        created_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_artifacts_project ON artifacts(project_id);

    CREATE TABLE IF NOT EXISTS prompt_channel_digests (
        project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
        agent_id TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
        channel TEXT NOT NULL,
        digest TEXT NOT NULL,
        updated_at REAL NOT NULL,
        PRIMARY KEY (project_id, agent_id, channel)
    );
    """
}
