-- V232: ScanCent health checks. The health-check Lambda (dev) runs the end-to-end suites and the
-- live sweep every day and when an admin presses "Check now"; the admin portal's Health page reads
-- the last run from here. One row per run, one row per check, one row per feature (152) per run.
-- Additive only. Old runs are pruned by the runner (keeps the last 90).

CREATE TABLE IF NOT EXISTS kshipra_core.health_runs (
    id            UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    trigger       VARCHAR(16) NOT NULL CHECK (trigger IN ('schedule', 'admin', 'manual')),
    triggered_by  TEXT        NULL,                 -- admin user_id for 'admin'
    status        VARCHAR(16) NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'passed', 'failed', 'error')),
    started_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    finished_at   TIMESTAMPTZ NULL,
    steps_total   INT         NOT NULL DEFAULT 0,
    steps_done    INT         NOT NULL DEFAULT 0,
    current_step  TEXT        NULL,
    summary       JSONB       NULL,                 -- counts by status, checks passed/failed, health index
    issues        JSONB       NULL,                 -- known-issues register at the time of the run
    error         TEXT        NULL
);

-- Only one run at a time: the suites share the dev test account.
CREATE UNIQUE INDEX IF NOT EXISTS uq_health_runs_one_running ON kshipra_core.health_runs ((status)) WHERE status = 'running';
CREATE INDEX IF NOT EXISTS idx_health_runs_started ON kshipra_core.health_runs (started_at DESC);

CREATE TABLE IF NOT EXISTS kshipra_core.health_check_results (
    run_id     UUID        NOT NULL REFERENCES kshipra_core.health_runs(id) ON DELETE CASCADE,
    check_key  VARCHAR(80) NOT NULL,
    kind       VARCHAR(24) NOT NULL,                -- End-to-end | Live API | Website page | Infrastructure | Unit tests
    suite      VARCHAR(64) NOT NULL,
    flow       VARCHAR(64) NOT NULL,
    name       TEXT        NOT NULL,
    ok         BOOLEAN     NOT NULL,
    ms         INT         NULL,
    evidence   TEXT        NULL,
    PRIMARY KEY (run_id, check_key)
);

CREATE TABLE IF NOT EXISTS kshipra_core.health_feature_results (
    run_id         UUID        NOT NULL REFERENCES kshipra_core.health_runs(id) ON DELETE CASCADE,
    feature_id     INT         NOT NULL,
    feature_group  VARCHAR(32) NOT NULL,
    area           VARCHAR(64) NOT NULL,
    name           TEXT        NOT NULL,
    dev_only       BOOLEAN     NOT NULL DEFAULT FALSE,
    status         VARCHAR(24) NOT NULL,            -- Healthy | Warning | Failing | Build tests only | Manual only | Untested | Retired
    depth_level    SMALLINT    NOT NULL,            -- 3 end-to-end, 2 live API, 1 unit only, 0 none
    confidence     SMALLINT    NULL,
    checks         INT         NOT NULL DEFAULT 0,
    e2e_checks     INT         NOT NULL DEFAULT 0,
    live_checks    INT         NOT NULL DEFAULT 0,
    failed_checks  INT         NOT NULL DEFAULT 0,
    manual_gap     TEXT        NULL,
    issues         TEXT        NULL,                -- issue ids, space separated
    check_keys     TEXT        NULL,                -- check_key values behind this feature, space separated
    PRIMARY KEY (run_id, feature_id)
);

GRANT SELECT, INSERT, UPDATE, DELETE ON kshipra_core.health_runs, kshipra_core.health_check_results,
    kshipra_core.health_feature_results TO kshipra_admin;
