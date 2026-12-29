CREATE DATABASE IF NOT EXISTS claude;

-- Transcript lines (ADR-0063). The ingester sends where each line came from
-- plus the line itself (raw) to claude.lines_in. Every other column is
-- computed here from raw, so a format change is fixed in SQL, not by
-- re-ingesting. lines_in keeps nothing: three materialized views split each
-- insert into claude.lines_store (the line, with each image's base64 cut out),
-- claude.images (each image once, as bytes) and claude.blocks. The view
-- claude.lines puts the images back and returns every line byte for byte.
--
-- An image is a JSON string value under the key "data" (a content block's
-- source) or "base64" (the Read tool's toolUseResult) that is 100 or more
-- base64 characters, standard alphabet, with nothing else in the string. It is
-- cut only when decoding and encoding it again gives the same characters, so
-- base64 with other padding, line breaks or the URL-safe alphabet stays in the
-- line. cut_ok rebuilds the line the way the view does and compares it with
-- raw; a line that does not come back exactly is stored whole.
--
-- Where the image went is not written into the text: image_offsets holds the
-- byte offset in lines_store.raw where each image's base64 goes back, and
-- image_hashes its SHA-256. A line can hold any text, this design included,
-- without a reader mistaking it for a reference.
CREATE TABLE IF NOT EXISTS claude.lines_in
(
    os_user       LowCardinality(String),
    project       LowCardinality(String),
    session_id    String,
    agent_id      String,
    file          String,
    byte_offset   UInt64,
    raw           String,
    ingested_at   DateTime64(3, 'UTC') DEFAULT now64(3),
    -- last timestamp the ingester saw earlier in the same file, for records
    -- that carry none of their own (mode, last-prompt, permission-mode)
    ts_hint       DateTime64(3, 'UTC') DEFAULT ingested_at,

    type          LowCardinality(String) DEFAULT JSONExtractString(raw, 'type'),
    subtype       LowCardinality(String) DEFAULT if(type = 'attachment', JSONExtractString(raw, 'attachment', 'type'), JSONExtractString(raw, 'subtype')),
    ts            DateTime64(3, 'UTC') DEFAULT coalesce(
        parseDateTime64BestEffortOrNull(JSONExtractString(raw, 'timestamp'), 3, 'UTC'),
        parseDateTime64BestEffortOrNull(JSONExtractString(raw, 'snapshot', 'timestamp'), 3, 'UTC'),
        if(JSONHas(raw, 'startTime'), fromUnixTimestamp64Milli(JSONExtractInt(raw, 'startTime'), 'UTC'), NULL),
        ts_hint),
    has_own_ts    Bool DEFAULT JSONHas(raw, 'timestamp'),
    uuid          String DEFAULT JSONExtractString(raw, 'uuid'),
    parent_uuid   String DEFAULT JSONExtractString(raw, 'parentUuid'),
    cwd           String DEFAULT JSONExtractString(raw, 'cwd'),
    git_branch    String DEFAULT JSONExtractString(raw, 'gitBranch'),
    version       LowCardinality(String) DEFAULT JSONExtractString(raw, 'version'),
    entrypoint    LowCardinality(String) DEFAULT JSONExtractString(raw, 'entrypoint'),
    is_sidechain  Bool DEFAULT JSONExtractBool(raw, 'isSidechain'),
    is_meta       Bool DEFAULT JSONExtractBool(raw, 'isMeta'),
    prompt_origin LowCardinality(String) DEFAULT JSONExtractString(raw, 'origin', 'kind'),
    is_tool_result Bool DEFAULT JSONHas(raw, 'toolUseResult'),
    model         LowCardinality(String) DEFAULT JSONExtractString(raw, 'message', 'model'),
    input_tokens          UInt64 DEFAULT JSONExtractUInt(raw, 'message', 'usage', 'input_tokens'),
    output_tokens         UInt64 DEFAULT JSONExtractUInt(raw, 'message', 'usage', 'output_tokens'),
    thinking_tokens       UInt64 DEFAULT JSONExtractUInt(raw, 'message', 'usage', 'output_tokens_details', 'thinking_tokens'),
    cache_read_tokens     UInt64 DEFAULT JSONExtractUInt(raw, 'message', 'usage', 'cache_read_input_tokens'),
    cache_creation_tokens UInt64 DEFAULT JSONExtractUInt(raw, 'message', 'usage', 'cache_creation_input_tokens'),
    duration_ms   UInt64 DEFAULT if(type = 'attachment', JSONExtractUInt(raw, 'attachment', 'durationMs'), JSONExtractUInt(raw, 'durationMs')),
    -- What the views requests, sessions and model_costs need, so a usage
    -- question reads these small columns instead of all of raw (22 GiB
    -- uncompressed, 3.6 GiB on disk on 2026-12-29: about 100k disk reads
    -- per query on the R730). request_id is an assistant line's requestId;
    -- cost_state is the whole line of a cost-state record (about 700 bytes,
    -- a few thousand rows). Both are empty for every other line.
    request_id    String DEFAULT if(type = 'assistant', JSONExtractString(raw, 'requestId'), ''),
    cost_state    String DEFAULT if(type = 'cost-state', raw, ''),

    -- The image split. cut_found: [key, base64] of each candidate string;
    -- cut_between: the text around them (one more element than cut_found).
    cut_found     Array(Array(String)) MATERIALIZED extractAllGroups(raw, '"(data|base64)":"([A-Za-z0-9+/]{100,}={0,2})"'),
    cut_between   Array(String) MATERIALIZED splitByRegexp('"(?:data|base64)":"[A-Za-z0-9+/]{100,}={0,2}"', raw),
    cut_stored    Array(Bool) MATERIALIZED arrayMap(m -> base64Encode(tryBase64Decode(m[2])) = m[2], cut_found),
    cut_segments  Array(String) MATERIALIZED arrayMap((m, s, b) -> concat(b, '"', m[1], '":"', if(s, '', m[2]), '"'), cut_found, cut_stored, arrayResize(cut_between, length(cut_found))),
    cut_raw       String MATERIALIZED concat(arrayStringConcat(cut_segments), cut_between[length(cut_between)]),
    cut_offsets   Array(UInt32) MATERIALIZED arrayFilter((o, s) -> s, arrayMap(c -> toUInt32(c - 1), arrayCumSum(arrayMap(x -> length(x), cut_segments))), cut_stored),
    cut_blobs     Array(String) MATERIALIZED arrayMap(m -> tryBase64Decode(m[2]), arrayFilter((m, s) -> s, cut_found, cut_stored)),
    cut_hashes    Array(FixedString(32)) MATERIALIZED arrayMap(b -> SHA256(b), cut_blobs),
    -- The same rebuild as the view claude.lines below; keep the two equal.
    cut_ok        Bool MATERIALIZED empty(cut_offsets) OR concat(
        arrayStringConcat(arrayMap(i -> concat(
            substring(cut_raw, if(i = 1, 1, cut_offsets[i - 1] + 1), cut_offsets[i] - if(i = 1, 0, cut_offsets[i - 1])),
            base64Encode(cut_blobs[i])), arrayEnumerate(cut_offsets))),
        substring(cut_raw, cut_offsets[length(cut_offsets)] + 1)) = raw
)
ENGINE = Null;

-- One row per transcript line as stored. raw is valid JSON with each image's
-- base64 replaced by an empty string, so JSONExtract* reads every other field
-- from it, faster than through the view. The derived columns are computed in
-- lines_in; to recompute one after a format fix, ALTER TABLE ... UPDATE it
-- from this raw. Weekly partitions: a week's parts stop merging once it is
-- over, so a backup chain copies them once (monthly ones were rewritten all
-- month long).
CREATE TABLE IF NOT EXISTS claude.lines_store
(
    os_user       LowCardinality(String),
    project       LowCardinality(String),
    session_id    String,
    agent_id      String,
    file          String,
    byte_offset   UInt64,
    raw           String CODEC(ZSTD(3)),
    image_hashes  Array(FixedString(32)),
    image_offsets Array(UInt32),
    ingested_at   DateTime64(3, 'UTC'),
    ts_hint       DateTime64(3, 'UTC'),
    type          LowCardinality(String),
    subtype       LowCardinality(String),
    ts            DateTime64(3, 'UTC'),
    has_own_ts    Bool,
    uuid          String,
    parent_uuid   String,
    cwd           String,
    git_branch    String,
    version       LowCardinality(String),
    entrypoint    LowCardinality(String),
    is_sidechain  Bool,
    is_meta       Bool,
    prompt_origin LowCardinality(String),
    is_tool_result Bool,
    model         LowCardinality(String),
    input_tokens          UInt64,
    output_tokens         UInt64,
    thinking_tokens       UInt64,
    cache_read_tokens     UInt64,
    cache_creation_tokens UInt64,
    duration_ms   UInt64,
    request_id    String,
    cost_state    String
)
ENGINE = MergeTree
PARTITION BY toMonday(ts)
ORDER BY (os_user, session_id, ts, byte_offset)
SETTINGS non_replicated_deduplication_window = 100000;

-- Each image once, decoded from base64, keyed by its SHA-256. ts is the time
-- of the first line that held it, so a week's partition stops changing once
-- the week is over. images_mv skips hashes already stored; copies that one
-- insert writes in two blocks merge away (ReplacingMergeTree). Small granules
-- because the view reads single images by hash.
CREATE TABLE IF NOT EXISTS claude.images
(
    hash        FixedString(32),
    data        String CODEC(ZSTD(1)),
    ts          DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
PARTITION BY toMonday(ts)
ORDER BY hash
SETTINGS index_granularity = 16, index_granularity_bytes = 1048576, non_replicated_deduplication_window = 100000;

CREATE MATERIALIZED VIEW IF NOT EXISTS claude.images_mv TO claude.images
DEFINER = default SQL SECURITY DEFINER
AS
SELECT hash, any(blob) AS data, min(ts) AS ts
FROM claude.lines_in
ARRAY JOIN cut_hashes AS hash, cut_blobs AS blob
WHERE cut_ok AND hash NOT IN (SELECT hash FROM claude.images)
GROUP BY hash;

CREATE MATERIALIZED VIEW IF NOT EXISTS claude.lines_store_mv TO claude.lines_store
DEFINER = default SQL SECURITY DEFINER
AS
SELECT
    os_user, project, session_id, agent_id, file, byte_offset,
    if(cut_ok, cut_raw, raw) AS raw,
    if(cut_ok, cut_hashes, []) AS image_hashes,
    if(cut_ok, cut_offsets, []) AS image_offsets,
    ingested_at, ts_hint, type, subtype, ts, has_own_ts, uuid, parent_uuid, cwd,
    git_branch, version, entrypoint, is_sidechain, is_meta, prompt_origin,
    is_tool_result, model, input_tokens, output_tokens, thinking_tokens,
    cache_read_tokens, cache_creation_tokens, duration_ms, request_id, cost_state
FROM claude.lines_in;

-- Reads claude.images one image at a time, for the view. The user
-- images_dict (users.xml) has no password, connects from inside the pod only
-- and may read claude.images and nothing else; a password here would be
-- copied into every backup and into this file.
CREATE DICTIONARY IF NOT EXISTS claude.images_dict
(
    hash String,
    data String
)
PRIMARY KEY hash
SOURCE(CLICKHOUSE(USER 'images_dict' DB 'claude' TABLE 'images'))
LAYOUT(COMPLEX_KEY_DIRECT());

-- Every line byte for byte, with the images put back: what restore, the
-- Session viewer backfill and anyone reading raw use. Columns other than raw
-- cost the same as on lines_store. Reading raw of a line whose image is not
-- in claude.images fails with an error rather than return the line without
-- it. The images_mv and lines_store_mv run in the same insert, and an insert
-- that fails is sent again with the same dedup token, which fills the gap.
-- SQL SECURITY INVOKER, so a reader needs dictGet on images_dict (users.xml):
-- ClickHouse 26.11 runs a DEFINER view for any other user as a sealed plan,
-- without pushing the reader's WHERE into it, so every line's images were
-- fetched and a one-session read by reader ran past 100 s (2026-12-26).
CREATE VIEW IF NOT EXISTS claude.lines
SQL SECURITY INVOKER
AS
SELECT
    os_user, project, session_id, agent_id, file, byte_offset,
    if(empty(s.image_offsets), s.raw, concat(
        arrayStringConcat(arrayMap((i, d) -> concat(
            substring(s.raw, if(i = 1, 1, s.image_offsets[i - 1] + 1), s.image_offsets[i] - if(i = 1, 0, s.image_offsets[i - 1])),
            if(throwIf(isNull(d), 'claude.lines: an image of this line is missing from claude.images') = 0, base64Encode(assumeNotNull(d)), '')),
            arrayEnumerate(s.image_offsets),
            arrayMap(h -> dictGetOrNull('claude.images_dict', 'data', tuple(toString(h))), s.image_hashes))),
        substring(s.raw, s.image_offsets[length(s.image_offsets)] + 1))) AS raw,
    ingested_at, ts_hint, type, subtype, ts, has_own_ts, uuid, parent_uuid, cwd,
    git_branch, version, entrypoint, is_sidechain, is_meta, prompt_origin,
    is_tool_result, model, input_tokens, output_tokens, thinking_tokens,
    cache_read_tokens, cache_creation_tokens, duration_ms
FROM claude.lines_store AS s;

-- One row per message content block: prompts, replies, thinking, tool calls
-- and tool results. Filled by blocks_mv from lines_in; rebuildable from lines.
CREATE TABLE IF NOT EXISTS claude.blocks
(
    os_user      LowCardinality(String),
    project      LowCardinality(String),
    session_id   String,
    agent_id     String,
    byte_offset  UInt64,
    block_index  UInt16,
    ts           DateTime64(3, 'UTC'),
    role         LowCardinality(String),
    is_tool_result_line Bool,
    prompt_origin LowCardinality(String),
    kind         LowCardinality(String),
    tool_name    LowCardinality(String),
    tool_use_id  String,
    is_error     Bool,
    text         String CODEC(ZSTD(3)),
    INDEX text_idx text TYPE text(tokenizer = splitByNonAlpha, preprocessor = lower(text))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (os_user, session_id, ts, byte_offset, block_index)
SETTINGS non_replicated_deduplication_window = 100000;

-- DEFINER: the view writes blocks with the admin's rights, so the ingest
-- user needs INSERT on lines_in only. Without it an insert by ingest lands in
-- lines_store and then fails in this view, leaving blocks behind.
CREATE MATERIALIZED VIEW IF NOT EXISTS claude.blocks_mv TO claude.blocks
DEFINER = default SQL SECURITY DEFINER
AS
WITH
    JSONType(raw, 'message', 'content') = 'String' AS is_plain,
    if(is_plain,
       [concat('{"type":"text","text":', JSONExtractRaw(raw, 'message', 'content'), '}')],
       JSONExtractArrayRaw(raw, 'message', 'content')) AS content
SELECT
    os_user, project, session_id, agent_id, byte_offset,
    toUInt16(idx - 1) AS block_index,
    ts,
    type AS role,
    is_tool_result AS is_tool_result_line,
    prompt_origin,
    JSONExtractString(b, 'type') AS kind,
    JSONExtractString(b, 'name') AS tool_name,
    if(kind = 'tool_use', JSONExtractString(b, 'id'), JSONExtractString(b, 'tool_use_id')) AS tool_use_id,
    JSONExtractBool(b, 'is_error') AS is_error,
    multiIf(
        kind = 'text', JSONExtractString(b, 'text'),
        kind = 'thinking', JSONExtractString(b, 'thinking'),
        kind = 'tool_use', JSONExtractRaw(b, 'input'),
        kind = 'tool_result',
            if(JSONType(b, 'content') = 'String',
               JSONExtractString(b, 'content'),
               arrayStringConcat(arrayMap(x -> JSONExtractString(x, 'text'), JSONExtractArrayRaw(b, 'content')), '\n')),
        '') AS text
FROM claude.lines_in
ARRAY JOIN content AS b, arrayEnumerate(content) AS idx
WHERE type IN ('user', 'assistant');

-- Side files: tool-results/*.txt (large tool outputs) and
-- subagents/*.meta.json. Replaced when a file changes.
CREATE TABLE IF NOT EXISTS claude.files
(
    os_user     LowCardinality(String),
    project     LowCardinality(String),
    session_id  String,
    path        String,
    kind        LowCardinality(String),
    mtime       DateTime64(3, 'UTC'),
    content     String CODEC(ZSTD(3)),
    INDEX content_idx content TYPE text(tokenizer = splitByNonAlpha, preprocessor = lower(content))
)
ENGINE = ReplacingMergeTree(mtime)
ORDER BY (os_user, session_id, path);

-- The rest of ~/.claude, ~/.codex and ~/.pi/agent
-- (docs/plans/2026-11-11-disposable-devvm.md):
-- what `homelab claude-sessions restore` writes back after a rebuild.
-- Credentials and caches are never sent; settings files arrive with secret
-- values replaced (redacted = 1). path is relative to the home directory.
-- Whole files, replaced when they change: plans, tasks, teams, todos,
-- file-history, settings, remote/ logs, Codex config and databases.
-- encoding: text | base64 (not UTF-8) | omitted (over 32 MiB, no content).
CREATE TABLE IF NOT EXISTS claude.home_files
(
    os_user     LowCardinality(String),
    path        String,
    kind        LowCardinality(String),
    mtime       DateTime64(3, 'UTC'),
    mode        UInt32,
    size        UInt64,
    encoding    LowCardinality(String),
    redacted    Bool,
    content     String CODEC(ZSTD(3)),
    ingested_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(ingested_at)
ORDER BY (os_user, path);

-- Append-only .jsonl files outside the transcripts (history.jsonl, Codex
-- session_index.jsonl, Pi subagent-artifacts transcripts; Codex rollouts
-- moved to codex_lines on 2026-12-20), one row per line like claude.lines.
-- generation changes when the file is read again from the start (replaced
-- or truncated); restore uses the newest generation only.
CREATE TABLE IF NOT EXISTS claude.home_lines
(
    os_user     LowCardinality(String),
    path        String,
    generation  String,
    byte_offset UInt64,
    mtime       DateTime64(3, 'UTC'),
    raw         String CODEC(ZSTD(3)),
    ingested_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(ingested_at)
ORDER BY (os_user, path, generation, byte_offset);

-- One row per API request. Claude Code writes one transcript line per content
-- block and repeats the message's usage on each, so token sums must come from
-- here, never from summing lines (that inflates them about 2.5x).
CREATE VIEW IF NOT EXISTS claude.requests AS
SELECT
    os_user,
    any(project) AS project,
    session_id,
    agent_id,
    request_id,
    min(ts) AS ts,
    any(model) AS model,
    max(input_tokens) AS input_tokens,
    max(output_tokens) AS output_tokens,
    max(thinking_tokens) AS thinking_tokens,
    max(cache_read_tokens) AS cache_read_tokens,
    max(cache_creation_tokens) AS cache_creation_tokens
FROM claude.lines_store
WHERE type = 'assistant' AND request_id != ''
GROUP BY os_user, session_id, agent_id, request_id;

-- One row per session; subagent requests are included in the token sums.
-- cost_usd sums the last cost-state of each Claude Code process (resuming
-- starts a new process). It is final once the session has exited; for a
-- running session it is the last snapshot Claude Code wrote, which can lag.
CREATE VIEW IF NOT EXISTS claude.sessions AS
SELECT s.*, r.api_requests, r.input_tokens, r.output_tokens, r.thinking_tokens,
       r.cache_read_tokens, r.cache_creation_tokens
FROM
(
    SELECT
        os_user,
        session_id,
        any(project) AS project,
        anyIf(cwd, cwd != '') AS cwd,
        anyIf(git_branch, git_branch != '') AS git_branch,
        minIf(ts, has_own_ts) AS started,
        maxIf(ts, has_own_ts) AS ended,
        dateDiff('second', started, ended) AS wall_seconds,
        countIf(type = 'user' AND agent_id = '' AND NOT is_tool_result AND NOT is_meta) AS prompts,
        countIf(type = 'user' AND agent_id = '' AND prompt_origin = 'human') AS human_prompts,
        uniqExactIf(agent_id, agent_id != '') AS subagents,
        countIf(type = 'system' AND subtype = 'compact_boundary') AS compactions,
        arraySum(maxMapIf([JSONExtractInt(cost_state, 'startTime')], [JSONExtractFloat(cost_state, 'totalCostUSD')], type = 'cost-state' AND agent_id = '').2) AS cost_usd,
        groupUniqArrayIf(model, model != '' AND model != '<synthetic>') AS models,
        anyIf(version, version != '') AS claude_version
    FROM claude.lines_store
    GROUP BY os_user, session_id
) AS s
LEFT JOIN
(
    SELECT
        os_user,
        session_id,
        count() AS api_requests,
        sum(input_tokens) AS input_tokens,
        sum(output_tokens) AS output_tokens,
        sum(thinking_tokens) AS thinking_tokens,
        sum(cache_read_tokens) AS cache_read_tokens,
        sum(cache_creation_tokens) AS cache_creation_tokens
    FROM claude.requests
    GROUP BY os_user, session_id
) AS r USING (os_user, session_id);

-- One row per session and model. cost-state's modelUsage is cumulative per
-- Claude Code process, so take each process's maximum and sum the processes,
-- as sessions.cost_usd does for the total. Use this for spend per model:
-- sessions.models lists every model a session used, so arrayJoin(models)
-- would credit the whole session's cost to each of them.
CREATE VIEW IF NOT EXISTS claude.model_costs AS
SELECT
    os_user,
    session_id,
    model,
    min(process_started) AS started,
    sum(cost) AS cost_usd,
    sum(input) AS input_tokens,
    sum(output) AS output_tokens,
    sum(cache_read) AS cache_read_tokens,
    sum(cache_creation) AS cache_creation_tokens
FROM
(
    SELECT
        os_user,
        session_id,
        mu.1 AS model,
        JSONExtractInt(cost_state, 'startTime') AS process_start,
        fromUnixTimestamp64Milli(process_start, 'UTC') AS process_started,
        max(JSONExtractFloat(mu.2, 'costUSD')) AS cost,
        max(JSONExtractUInt(mu.2, 'inputTokens')) AS input,
        max(JSONExtractUInt(mu.2, 'outputTokens')) AS output,
        max(JSONExtractUInt(mu.2, 'cacheReadInputTokens')) AS cache_read,
        max(JSONExtractUInt(mu.2, 'cacheCreationInputTokens')) AS cache_creation
    FROM claude.lines_store
    ARRAY JOIN JSONExtractKeysAndValuesRaw(cost_state, 'modelUsage') AS mu
    WHERE type = 'cost-state' AND agent_id = ''
    GROUP BY os_user, session_id, model, process_start
)
GROUP BY os_user, session_id, model;

-- One row per finished turn, from Claude Code's turn_duration records.
CREATE VIEW IF NOT EXISTS claude.turns AS
SELECT
    os_user, project, session_id, agent_id, ts,
    duration_ms,
    JSONExtractUInt(raw, 'messageCount') AS message_count
FROM claude.lines_store
WHERE type = 'system' AND subtype = 'turn_duration';

-- ===== Pi and Codex (ADR-0051) ==============================================

-- Pi session files (~/.pi/agent/sessions), one row per line, abandoned
-- branches included. The ingester sends where the line came from and the
-- line; every other column is computed from raw. path is relative to the
-- home. generation changes when the file is read again from the start;
-- restore uses the newest generation only. A fork repeats its parent's lines
-- byte for byte: an oracle fork under the session directory, and a /fork,
-- /clone or branch to a new file, which is a new main file with a new
-- session_id. Sum tokens and cost from pi_sessions, or dedupe with
-- LIMIT 1 BY os_user, cityHash64(raw).
CREATE TABLE IF NOT EXISTS claude.pi_lines
(
    os_user        LowCardinality(String),
    project        LowCardinality(String),
    session_id     String,
    agent_id       String,
    path           String,
    generation     String,
    byte_offset    UInt64,
    mtime          DateTime64(3, 'UTC'),
    raw            String CODEC(ZSTD(3)),
    ingested_at    DateTime64(3, 'UTC') DEFAULT now64(3),

    type           LowCardinality(String) DEFAULT JSONExtractString(raw, 'type'),
    entry_id       String DEFAULT JSONExtractString(raw, 'id'),
    parent_id      String DEFAULT JSONExtractString(raw, 'parentId'),
    ts             DateTime64(3, 'UTC') DEFAULT coalesce(parseDateTime64BestEffortOrNull(JSONExtractString(raw, 'timestamp'), 3, 'UTC'), mtime),
    role           LowCardinality(String) DEFAULT if(type = 'message', JSONExtractString(raw, 'message', 'role'), ''),
    cwd            String DEFAULT if(type = 'session', JSONExtractString(raw, 'cwd'), ''),
    parent_session String DEFAULT if(type = 'session', JSONExtractString(raw, 'parentSession'), ''),
    name           String DEFAULT if(type = 'session_info', JSONExtractString(raw, 'name'), ''),
    model          LowCardinality(String) DEFAULT multiIf(type = 'message', JSONExtractString(raw, 'message', 'model'), type = 'model_change', JSONExtractString(raw, 'modelId'), JSONExtractString(raw, 'model')),
    provider       LowCardinality(String) DEFAULT if(type = 'message', JSONExtractString(raw, 'message', 'provider'), JSONExtractString(raw, 'provider')),
    -- the usage object that counts toward the session, else '': assistant
    -- replies, usage entries, compaction and branch summaries (never a
    -- toolResult's: the subagent tool reports its child's cost, which the
    -- child's run file already holds)
    usage_json     String DEFAULT multiIf(type = 'message' AND role = 'assistant', JSONExtractRaw(raw, 'message', 'usage'), type IN ('usage', 'compaction', 'branch_summary'), JSONExtractRaw(raw, 'usage'), ''),
    input_tokens       UInt64 DEFAULT JSONExtractUInt(usage_json, 'input'),
    output_tokens      UInt64 DEFAULT JSONExtractUInt(usage_json, 'output'),
    cache_read_tokens  UInt64 DEFAULT JSONExtractUInt(usage_json, 'cacheRead'),
    cache_write_tokens UInt64 DEFAULT JSONExtractUInt(usage_json, 'cacheWrite'),
    reasoning_tokens   UInt64 DEFAULT JSONExtractUInt(usage_json, 'reasoning'),
    cost_usd           Float64 DEFAULT JSONExtractFloat(usage_json, 'cost', 'total')
)
ENGINE = ReplacingMergeTree(ingested_at)
PARTITION BY toYYYYMM(ts)
ORDER BY (os_user, session_id, path, generation, byte_offset)
SETTINGS non_replicated_deduplication_window = 100000;

-- One row per Pi message content block: prompts, replies, thinking, tool
-- calls and tool results. Filled by pi_blocks_mv; rebuildable from pi_lines.
CREATE TABLE IF NOT EXISTS claude.pi_blocks
(
    os_user      LowCardinality(String),
    project      LowCardinality(String),
    session_id   String,
    agent_id     String,
    path         String,
    generation   String,
    byte_offset  UInt64,
    block_index  UInt16,
    ts           DateTime64(3, 'UTC'),
    role         LowCardinality(String),
    kind         LowCardinality(String),
    tool_name    LowCardinality(String),
    tool_call_id String,
    is_error     Bool,
    text         String CODEC(ZSTD(3)),
    INDEX text_idx text TYPE text(tokenizer = splitByNonAlpha, preprocessor = lower(text))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (os_user, session_id, ts, byte_offset, block_index)
SETTINGS non_replicated_deduplication_window = 100000;

-- DEFINER as on blocks_mv: ingest holds INSERT on pi_lines only.
CREATE MATERIALIZED VIEW IF NOT EXISTS claude.pi_blocks_mv TO claude.pi_blocks
DEFINER = default SQL SECURITY DEFINER
AS
WITH
    JSONType(raw, 'message', 'content') = 'String' AS is_plain,
    if(is_plain,
       [concat('{"type":"text","text":', JSONExtractRaw(raw, 'message', 'content'), '}')],
       JSONExtractArrayRaw(raw, 'message', 'content')) AS content
SELECT
    os_user, project, session_id, agent_id, path, generation, byte_offset,
    toUInt16(idx - 1) AS block_index,
    ts,
    role,
    if(role = 'toolResult', 'toolResult', JSONExtractString(b, 'type')) AS kind,
    if(role = 'toolResult', JSONExtractString(raw, 'message', 'toolName'), JSONExtractString(b, 'name')) AS tool_name,
    if(role = 'toolResult', JSONExtractString(raw, 'message', 'toolCallId'), JSONExtractString(b, 'id')) AS tool_call_id,
    JSONExtractBool(raw, 'message', 'isError') AS is_error,
    multiIf(
        JSONExtractString(b, 'type') = 'thinking', JSONExtractString(b, 'thinking'),
        JSONExtractString(b, 'type') = 'toolCall', JSONExtractRaw(b, 'arguments'),
        JSONExtractString(b, 'text')) AS text
FROM claude.pi_lines
ARRAY JOIN content AS b, arrayEnumerate(content) AS idx
WHERE type = 'message' AND role IN ('user', 'assistant', 'toolResult');

-- One row per Pi session (main file, subagent runs and forks together). A
-- line that repeats one already counted, byte for byte, is counted once for
-- the user, in the session that started first; inside a session the copy in
-- the main file (agent_id '') is kept. So a /fork or /clone child shows only
-- its own work, and the inherited spend stays with the parent. cost_usd is
-- the sum of the cost Pi recorded per reply, per usage entry and per
-- compaction or branch summary. The dedupe groups by a hash of raw and keeps
-- only the small columns of the chosen copy, so raw is read once and never
-- sorted.
CREATE VIEW IF NOT EXISTS claude.pi_sessions AS
SELECT
    os_user,
    session_id,
    any(project) AS project,
    anyIf(cwd, type = 'session' AND agent_id = '') AS cwd,
    argMaxIf(name, ts, type = 'session_info' AND agent_id = '') AS session_name,
    min(ts) AS started,
    max(ts) AS ended,
    dateDiff('second', started, ended) AS wall_seconds,
    countIf(role = 'user' AND agent_id = '') AS prompts,
    uniqExactIf(agent_id, agent_id != '') AS subagents,
    countIf(type = 'compaction') AS compactions,
    countIf(role = 'assistant') AS api_requests,
    sum(input_tokens) AS input_tokens,
    sum(output_tokens) AS output_tokens,
    sum(cache_read_tokens) AS cache_read_tokens,
    sum(cache_write_tokens) AS cache_write_tokens,
    sum(reasoning_tokens) AS reasoning_tokens,
    sum(cost_usd) AS cost_usd,
    groupUniqArrayIf(model, model != '') AS models
FROM
(
    SELECT
        os_user,
        k.1 AS session_id, k.2 AS agent_id, k.3 AS project, k.4 AS type, k.5 AS ts,
        k.6 AS role, k.7 AS cwd, k.8 AS name, k.9 AS model,
        k.10 AS input_tokens, k.11 AS output_tokens, k.12 AS cache_read_tokens,
        k.13 AS cache_write_tokens, k.14 AS reasoning_tokens, k.15 AS cost_usd
    FROM
    (
        SELECT
            l.os_user AS os_user,
            argMin((l.session_id, l.agent_id, l.project, l.type, l.ts, l.role, l.cwd, l.name, l.model,
                    l.input_tokens, l.output_tokens, l.cache_read_tokens, l.cache_write_tokens,
                    l.reasoning_tokens, l.cost_usd),
                   (h.header_ts, l.session_id, l.agent_id, l.path, l.generation, l.byte_offset)) AS k
        FROM claude.pi_lines AS l
        INNER JOIN
        (
            SELECT os_user, session_id,
                   ifNull(minIfOrNull(ts, type = 'session' AND agent_id = ''), min(ts)) AS header_ts
            FROM claude.pi_lines
            GROUP BY os_user, session_id
        ) AS h ON l.os_user = h.os_user AND l.session_id = h.session_id
        GROUP BY l.os_user, cityHash64(l.raw)
    )
)
GROUP BY os_user, session_id;

-- Codex rollouts (~/.codex/sessions and archived_sessions), one row per line.
-- Moved out of home_lines on 2026-12-20 (ADR-0051). input_tokens etc. are one
-- API request's usage (token_usage_record lines, newer Codex only); cum_* are
-- the running totals Codex writes in event_msg token_count. Codex counts
-- cached tokens inside input_tokens.
CREATE TABLE IF NOT EXISTS claude.codex_lines
(
    os_user        LowCardinality(String),
    session_id     String,
    path           String,
    generation     String,
    byte_offset    UInt64,
    mtime          DateTime64(3, 'UTC'),
    raw            String CODEC(ZSTD(3)),
    ingested_at    DateTime64(3, 'UTC') DEFAULT now64(3),

    type           LowCardinality(String) DEFAULT JSONExtractString(raw, 'type'),
    item_type      LowCardinality(String) DEFAULT JSONExtractString(raw, 'payload', 'type'),
    role           LowCardinality(String) DEFAULT JSONExtractString(raw, 'payload', 'role'),
    ts             DateTime64(3, 'UTC') DEFAULT coalesce(parseDateTime64BestEffortOrNull(JSONExtractString(raw, 'timestamp'), 3, 'UTC'), mtime),
    cwd            String DEFAULT if(type IN ('session_meta', 'turn_context'), JSONExtractString(raw, 'payload', 'cwd'), ''),
    model          LowCardinality(String) DEFAULT if(type IN ('turn_context', 'token_usage_record'), JSONExtractString(raw, 'payload', 'model'), ''),
    originator     LowCardinality(String) DEFAULT if(type = 'session_meta', JSONExtractString(raw, 'payload', 'originator'), ''),
    cli_version    LowCardinality(String) DEFAULT if(type = 'session_meta', JSONExtractString(raw, 'payload', 'cli_version'), ''),
    parent_session String DEFAULT if(type = 'session_meta', JSONExtractString(raw, 'payload', 'source', 'subagent', 'thread_spawn', 'parent_thread_id'), ''),
    response_id    String DEFAULT if(type = 'token_usage_record', JSONExtractString(raw, 'payload', 'response_id'), ''),
    input_tokens        UInt64 DEFAULT if(type = 'token_usage_record', JSONExtractUInt(raw, 'payload', 'usage', 'input_tokens'), 0),
    cached_input_tokens UInt64 DEFAULT if(type = 'token_usage_record', JSONExtractUInt(raw, 'payload', 'usage', 'cached_input_tokens'), 0),
    output_tokens       UInt64 DEFAULT if(type = 'token_usage_record', JSONExtractUInt(raw, 'payload', 'usage', 'output_tokens'), 0),
    reasoning_tokens    UInt64 DEFAULT if(type = 'token_usage_record', JSONExtractUInt(raw, 'payload', 'usage', 'reasoning_output_tokens'), 0),
    cum_input_tokens        UInt64 DEFAULT if(item_type = 'token_count', JSONExtractUInt(raw, 'payload', 'info', 'total_token_usage', 'input_tokens'), 0),
    cum_cached_input_tokens UInt64 DEFAULT if(item_type = 'token_count', JSONExtractUInt(raw, 'payload', 'info', 'total_token_usage', 'cached_input_tokens'), 0),
    cum_output_tokens       UInt64 DEFAULT if(item_type = 'token_count', JSONExtractUInt(raw, 'payload', 'info', 'total_token_usage', 'output_tokens'), 0),
    cum_reasoning_tokens    UInt64 DEFAULT if(item_type = 'token_count', JSONExtractUInt(raw, 'payload', 'info', 'total_token_usage', 'reasoning_output_tokens'), 0)
)
ENGINE = ReplacingMergeTree(ingested_at)
PARTITION BY toYYYYMM(ts)
ORDER BY (os_user, session_id, path, generation, byte_offset)
SETTINGS non_replicated_deduplication_window = 100000;

-- One row per Codex message content block, tool call and tool output.
-- Filled by codex_blocks_mv; rebuildable from codex_lines.
CREATE TABLE IF NOT EXISTS claude.codex_blocks
(
    os_user      LowCardinality(String),
    session_id   String,
    path         String,
    generation   String,
    byte_offset  UInt64,
    block_index  UInt16,
    ts           DateTime64(3, 'UTC'),
    role         LowCardinality(String),
    kind         LowCardinality(String),
    tool_name    LowCardinality(String),
    call_id      String,
    text         String CODEC(ZSTD(3)),
    INDEX text_idx text TYPE text(tokenizer = splitByNonAlpha, preprocessor = lower(text))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (os_user, session_id, ts, byte_offset, block_index)
SETTINGS non_replicated_deduplication_window = 100000;

-- DEFINER as on blocks_mv: ingest holds INSERT on codex_lines only.
-- Reasoning items are left out: their summary is empty and their content
-- encrypted.
CREATE MATERIALIZED VIEW IF NOT EXISTS claude.codex_blocks_mv TO claude.codex_blocks
DEFINER = default SQL SECURITY DEFINER
AS
WITH if(item_type = 'message', JSONExtractArrayRaw(raw, 'payload', 'content'), [JSONExtractRaw(raw, 'payload')]) AS content
SELECT
    os_user, session_id, path, generation, byte_offset,
    toUInt16(idx - 1) AS block_index,
    ts,
    role,
    if(item_type = 'message', JSONExtractString(b, 'type'), item_type) AS kind,
    JSONExtractString(b, 'name') AS tool_name,
    JSONExtractString(b, 'call_id') AS call_id,
    multiIf(
        item_type = 'message', JSONExtractString(b, 'text'),
        item_type = 'function_call', JSONExtractString(b, 'arguments'),
        item_type = 'custom_tool_call', JSONExtractString(b, 'input'),
        JSONType(b, 'output') = 'String', JSONExtractString(b, 'output'),
        arrayStringConcat(arrayMap(x -> JSONExtractString(x, 'text'), JSONExtractArrayRaw(b, 'output')), '\n')) AS text
FROM claude.codex_lines
ARRAY JOIN content AS b, arrayEnumerate(content) AS idx
WHERE type = 'response_item' AND item_type IN ('message', 'function_call', 'function_call_output', 'custom_tool_call', 'custom_tool_call_output');

-- One row per Codex session. A rollout moved to archived_sessions is stored
-- under both paths; lines are counted once. Tokens are the largest running
-- total Codex wrote; input_tokens excludes cached tokens, as on the Claude
-- and Pi views. Codex records no cost. A forked rollout (its first
-- session_meta has forked_from_id) first repeats the parent's events,
-- re-stamped, with running totals that go on from the parent's. Its own part
-- starts at the first task_started whose started_at is at or after the
-- fork's creation; the view counts prompts, turns and requests from there
-- and subtracts the largest total written before it.
CREATE VIEW IF NOT EXISTS claude.codex_sessions AS
SELECT
    os_user,
    session_id,
    argMinIf(cwd, byte_offset, cwd != '') AS cwd,
    min(ts) AS started,
    max(ts) AS ended,
    dateDiff('second', started, ended) AS wall_seconds,
    argMinIf(originator, byte_offset, originator != '') AS originator,
    argMinIf(cli_version, byte_offset, cli_version != '') AS cli_version,
    anyIf(parent_session, parent_session != '') AS parent_session,
    -- Codex up to 0.144 writes event_msg user_message for a prompt; 0.153 and
    -- later write event_msg item_completed with a UserMessage item instead.
    -- No rollout holds both. An answer typed during a turn is a UserMessage
    -- too, so prompts can exceed turns.
    countIf(own AND type = 'event_msg' AND (item_type = 'user_message'
            OR (item_type = 'item_completed' AND JSONExtractString(raw, 'payload', 'item', 'type') = 'UserMessage'))) AS prompts,
    countIf(own AND type = 'event_msg' AND item_type = 'task_complete') AS turns,
    if(countIf(own AND type = 'token_usage_record') > 0, countIf(own AND type = 'token_usage_record'),
       uniqExactIf((cum_input_tokens, cum_output_tokens), own AND item_type = 'token_count' AND cum_input_tokens > 0)) AS api_requests,
    toUInt64(greatest(
        (toInt64(maxIf(cum_input_tokens, own)) - toInt64(maxIf(cum_input_tokens, NOT own)))
        - (toInt64(maxIf(cum_cached_input_tokens, own)) - toInt64(maxIf(cum_cached_input_tokens, NOT own))), 0)) AS input_tokens,
    toUInt64(greatest(toInt64(maxIf(cum_cached_input_tokens, own)) - toInt64(maxIf(cum_cached_input_tokens, NOT own)), 0)) AS cache_read_tokens,
    toUInt64(greatest(toInt64(maxIf(cum_output_tokens, own)) - toInt64(maxIf(cum_output_tokens, NOT own)), 0)) AS output_tokens,
    toUInt64(greatest(toInt64(maxIf(cum_reasoning_tokens, own)) - toInt64(maxIf(cum_reasoning_tokens, NOT own)), 0)) AS reasoning_tokens,
    groupUniqArrayIf(model, own AND model != '') AS models,
    CAST(NULL AS Nullable(Float64)) AS cost_usd
FROM
(
    SELECT l.*,
           NOT f.forked OR l.byte_offset = f.meta_offset OR l.byte_offset >= f.own_from AS own
    FROM (SELECT * FROM claude.codex_lines FINAL LIMIT 1 BY os_user, session_id, cityHash64(raw)) AS l
    INNER JOIN
    (
        SELECT os_user, session_id, meta_offset,
               JSONExtractString(first_meta, 'payload', 'forked_from_id') != '' AS forked,
               toUInt32(toUnixTimestamp(parseDateTime64BestEffortOrZero(JSONExtractString(first_meta, 'payload', 'timestamp'), 3, 'UTC'))) AS created_s,
               arrayFirstIndex(x -> x.2 >= created_s, starts) AS own_idx,
               if(own_idx = 0, toUInt64(18446744073709551615), starts[own_idx].1) AS own_from
        FROM
        (
            SELECT os_user, session_id,
                   argMinIf(raw, byte_offset, type = 'session_meta') AS first_meta,
                   minIf(byte_offset, type = 'session_meta') AS meta_offset,
                   arraySort(groupArrayIf((byte_offset, toUInt32(JSONExtractUInt(raw, 'payload', 'started_at'))),
                                          type = 'event_msg' AND item_type = 'task_started')) AS starts
            FROM claude.codex_lines FINAL
            GROUP BY os_user, session_id
        )
    ) AS f USING (os_user, session_id)
)
GROUP BY os_user, session_id;

-- Every session of every harness. cost_usd is NULL for Codex. Codex project
-- is its cwd (Codex has no project slug). Filter by os_user and session_id:
-- the claude half reads claude.sessions, which aggregates all of claude.lines
-- and runs past the 30 s gateway timeout without that filter. For counts
-- across users, query pi_sessions and codex_sessions directly.
CREATE VIEW IF NOT EXISTS claude.all_sessions AS
SELECT 'claude' AS harness, os_user, session_id, toString(project) AS project, cwd, started, ended,
       toUInt64(prompts) AS prompts, toUInt64(api_requests) AS api_requests,
       toUInt64(input_tokens) AS input_tokens, toUInt64(output_tokens) AS output_tokens,
       toUInt64(cache_read_tokens) AS cache_read_tokens, toUInt64(cache_creation_tokens) AS cache_write_tokens,
       CAST(models AS Array(String)) AS models, CAST(cost_usd AS Nullable(Float64)) AS cost_usd
FROM claude.sessions
UNION ALL
SELECT 'pi', os_user, session_id, toString(project), cwd, started, ended,
       toUInt64(prompts), toUInt64(api_requests), toUInt64(input_tokens), toUInt64(output_tokens),
       toUInt64(cache_read_tokens), toUInt64(cache_write_tokens),
       CAST(models AS Array(String)), CAST(cost_usd AS Nullable(Float64))
FROM claude.pi_sessions
UNION ALL
SELECT 'codex', os_user, session_id, cwd, cwd, started, ended,
       toUInt64(prompts), toUInt64(api_requests), toUInt64(input_tokens), toUInt64(output_tokens),
       toUInt64(cache_read_tokens), toUInt64(0),
       CAST(models AS Array(String)), cost_usd
FROM claude.codex_sessions;

-- Agent pool (specs/003-agent-pool, usage.table): one row per request that
-- went through the Pool (CLIProxyAPI), copied from its usage queue by the
-- collector sidecar in stacks/agent-pool as pool_writer. client is the name in
-- the caller's Client key, never the key. subscription is CLIProxyAPI's
-- auth_index of the Agent subscription that served it; account is its label
-- (the sign-in's email, or a hash of a config-held key). cached_tokens is
-- CLIProxyAPI's own figure: cache reads, or cache writes when there were no
-- reads; the cache_* columns split them. list_usd is the request at Anthropic's
-- list price (0 for an unpriced model); ratelimit holds the upstream's
-- anthropic-ratelimit-unified-* and x-codex-* response headers, for
-- calibrating the simulated plan limits (spec 003, limits.*). session_id is
-- the client's session (Claude Code's X-Claude-Code-Session-Id) and joins
-- claude.files for the project; harness is the client program, from
-- user_agent (usage.by-project). source is 'pool' for a request the collector
-- copied, or 'transcript' for a user's Claude Code or pi request from before
-- that user joined the Pool, loaded once from claude.lines and claude.pi_lines
-- and priced the same way, so the limits dashboard has history
-- (limits.history). request_id is then Anthropic's requestId or pi's entry id.
CREATE TABLE IF NOT EXISTS claude.pool_requests
(
    ts               DateTime64(3, 'UTC'),
    request_id       String,
    client           LowCardinality(String),
    subscription     LowCardinality(String),
    account          LowCardinality(String),
    auth_type        LowCardinality(String),
    provider         LowCardinality(String),
    model            LowCardinality(String),
    alias            LowCardinality(String),
    endpoint         LowCardinality(String),
    input_tokens     UInt64,
    output_tokens    UInt64,
    reasoning_tokens UInt64,
    cached_tokens    UInt64,
    total_tokens     UInt64,
    latency_ms       UInt32,
    failed           Bool,
    cache_read_tokens     UInt64,
    cache_write_5m_tokens UInt64,
    cache_write_1h_tokens UInt64,
    speed            LowCardinality(String),
    list_usd         Float64,
    ratelimit        Map(LowCardinality(String), String),
    session_id       String,
    user_agent       String,
    harness          LowCardinality(String),
    source           LowCardinality(String) DEFAULT 'pool'
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (client, ts);

-- ===== netsec ===============================================================
-- What the network IDS records (docs/plans/2026-11-10-network-ids.md,
-- docs/architecture/network-security-monitoring.md). Written by the netsec
-- Vector (stacks/netsec) as netsec_writer; read by Viktor as netsec_reader.
-- The nightly snapshot (snapshot.sh) saves every table here, the raw tables
-- included since 2026-12-26 (ADR-0063).
-- Addresses are IPv6 columns; IPv4 arrives as text and is stored mapped.
CREATE DATABASE IF NOT EXISTS netsec;

-- One row per NetFlow record from OPNsense (lan, opt1) via goflow2. 365 days.
CREATE TABLE IF NOT EXISTS netsec.flows
(
    ts        DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    ts_start  DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    received  DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    exporter  LowCardinality(String),
    src_ip    IPv6,
    dst_ip    IPv6,
    src_port  UInt16,
    dst_port  UInt16,
    proto     LowCardinality(String),
    etype     LowCardinality(String),
    bytes     UInt64 CODEC(T64, ZSTD(1)),
    packets   UInt64 CODEC(T64, ZSTD(1)),
    tcp_flags UInt16,
    in_if     UInt32,
    out_if    UInt32,
    next_hop  LowCardinality(String),
    src_net   LowCardinality(String),
    dst_net   LowCardinality(String)
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), src_ip, dst_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- Suricata EVE events (alert, dns, tls, http, ssh). 365 days.
-- Common fields are typed; the whole event is kept in payload.
CREATE TABLE IF NOT EXISTS netsec.eve
(
    ts            DateTime64(6, 'UTC') CODEC(Delta, ZSTD(1)),
    event_type    LowCardinality(String),
    in_iface      LowCardinality(String),
    src_ip        IPv6,
    dest_ip       IPv6,
    src_port      UInt16,
    dest_port     UInt16,
    proto         LowCardinality(String),
    app_proto     LowCardinality(String),
    flow_id       UInt64,
    community_id  String,
    signature_id  UInt32,
    signature     LowCardinality(String),
    category      LowCardinality(String),
    severity      UInt8,
    dns_rrname    String,
    tls_sni       String,
    http_hostname String,
    payload       JSON(max_dynamic_paths = 256,
                       SKIP REGEXP '^http\\.(request|response)_headers',
                       SKIP REGEXP '^(packet|payload|payload_printable)$') CODEC(ZSTD(3))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (event_type, toStartOfHour(ts), src_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
-- A Wide part keeps every JSON path of payload in files of its own: about
-- 2,000 files for EVE's ~120 paths, against 6-9 in a Compact part. With the
-- default 10 MiB, each merge of the day's newest parts wrote a new Wide part,
-- most of the files ClickHouse created (2026-12-29). Below 128 MiB
-- uncompressed (about 3 hours of EVE) parts stay Compact; the day's large
-- parts are still Wide. Set live with ALTER TABLE ... MODIFY SETTING.
SETTINGS min_bytes_for_wide_part = 134217728;

-- Pod DNS lookups logged by node-local-dns, sent by Alloy over OTLP (phase 4). 365 days.
CREATE TABLE IF NOT EXISTS netsec.dns_queries
(
    ts        DateTime64(6, 'UTC') CODEC(Delta, ZSTD(1)),
    client_ip IPv6,
    qname     String,
    qtype     LowCardinality(String),
    rcode     LowCardinality(String),
    answers   Array(String) CODEC(ZSTD(3))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), client_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- Tetragon process and connect events from k8s nodes (phase 4b). 365 days.
CREATE TABLE IF NOT EXISTS netsec.tetragon
(
    ts            DateTime64(6, 'UTC') CODEC(Delta, ZSTD(1)),
    node          LowCardinality(String),
    event_type    LowCardinality(String),
    namespace     LowCardinality(String),
    pod           String,
    container     LowCardinality(String),
    binary        String,
    arguments     String CODEC(ZSTD(3)),
    parent_binary String,
    dst_ip        IPv6,
    dst_port      UInt16,
    payload       JSON(max_dynamic_paths = 256) CODEC(ZSTD(3))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (event_type, toStartOfHour(ts), namespace, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- OPNsense HAProxy connection log for the internet-facing mail frontends
-- (25, 465, 587, 993). Their clients reach the mailserver through HAProxy on
-- OPNsense, so flows and eve show OPNsense as the source; this table keeps
-- the real client address. 365 days.
CREATE TABLE IF NOT EXISTS netsec.haproxy
(
    ts            DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    client_ip     IPv6,
    client_port   UInt16,
    frontend_ip   IPv6,
    frontend_port UInt16,
    frontend      LowCardinality(String),
    backend       LowCardinality(String),
    server        LowCardinality(String),
    connect_ms    Int32,
    duration_ms   Int64,
    bytes_in      UInt64,
    bytes_out     UInt64,
    termination   LowCardinality(String)
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (frontend, toStartOfHour(ts), client_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- Hourly rollups, kept forever (no TTL). Raw tables keep 365 days; these keep
-- the patterns: who talked to whom, on which port, how much, and which
-- signatures, names, SNIs, JA4s, user agents and SSH versions were seen.
-- Measured 2026-11-11: about 3.5 GB a year, most of it flows_hourly.
--
-- Each table is a SummingMergeTree whose ORDER BY holds every dimension, so
-- merges add up the counters. Rows for one key can sit in several parts until
-- a merge: always aggregate with sum() and GROUP BY, never read n directly.
--
-- Partitioned by day, not month. ClickHouse merges a small part into the
-- partition's main part after almost every insert, so a month partition got
-- rewritten whole about once a minute (tetragon_hourly: ~10 GB/day written for
-- a 5 MB month). A day partition bounds each rewrite to that day's rows.
-- Moved live on 2026-12-10: new table, EXCHANGE TABLES (the views follow the
-- table name), then INSERT SELECT of the old rows.
--
-- Each materialized view fills its table on insert into the raw table. The
-- views count only rows with ts >= 2026-11-11 12:05:00 UTC, the moment they
-- went live; older rows were backfilled once with the same SELECT and
-- ts < that moment, so nothing is counted twice.
--
-- DEFINER = default SQL SECURITY DEFINER, as on claude.blocks_mv: netsec_writer
-- holds INSERT only, and a view running with its rights fails every raw
-- insert after writing the raw rows (Vector then logs the batch as dropped).
-- That happened for 21 minutes on 2026-11-11.
--
-- A flow crossing VLAN 10 and 20 is logged on both interfaces, so counts in
-- the eve_* rollups include both copies, as in netsec.eve.

-- NetFlow, per hour and pair. port is the lower of the two ports: the service
-- port for client-server traffic, so both directions of one connection share it.
-- Its view cuts on received (arrival), not ts, from 2026-11-11 12:13:00 UTC:
-- OPNsense exports a long flow only at its active timeout, so a record can
-- arrive about 5 minutes after its ts (313 s seen), and a ts cutoff misses it.
CREATE TABLE IF NOT EXISTS netsec.flows_hourly
(
    hour    DateTime('UTC'),
    src_ip  IPv6,
    dst_ip  IPv6,
    port    UInt16,
    proto   LowCardinality(String),
    flows   UInt64,
    bytes   UInt64,
    packets UInt64
)
ENGINE = SummingMergeTree((flows, bytes, packets))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, src_ip, dst_ip, port, proto);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.flows_hourly_mv TO netsec.flows_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, src_ip, dst_ip, least(src_port, dst_port) AS port, proto,
       count() AS flows, sum(bytes) AS bytes, sum(packets) AS packets
FROM netsec.flows
WHERE received >= toDateTime64('2026-11-11 12:13:00', 3, 'UTC')
GROUP BY hour, src_ip, dst_ip, port, proto;

-- Suricata alerts, per hour, signature and pair.
CREATE TABLE IF NOT EXISTS netsec.eve_alert_hourly
(
    hour         DateTime('UTC'),
    signature_id UInt32,
    signature    LowCardinality(String),
    category     LowCardinality(String),
    severity     UInt8,
    src_ip       IPv6,
    dest_ip      IPv6,
    dest_port    UInt16,
    proto        LowCardinality(String),
    n            UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, signature_id, src_ip, dest_ip, dest_port, proto, signature, category, severity);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.eve_alert_hourly_mv TO netsec.eve_alert_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, signature_id, signature, category, severity,
       src_ip, dest_ip, dest_port, proto, count() AS n
FROM netsec.eve
WHERE event_type = 'alert' AND ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Suricata DNS answers, per hour, client and name. EVE logs a response from
-- the server, so the client is dest_ip and the resolver is src_ip.
CREATE TABLE IF NOT EXISTS netsec.eve_dns_hourly
(
    hour      DateTime('UTC'),
    client_ip IPv6,
    server_ip IPv6,
    rrname    String,
    rrtype    LowCardinality(String),
    rcode     LowCardinality(String),
    n         UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, client_ip, rrname, server_ip, rrtype, rcode);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.eve_dns_hourly_mv TO netsec.eve_dns_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, dest_ip AS client_ip, src_ip AS server_ip, dns_rrname AS rrname,
       JSONExtractString(toString(arrayElement(payload.dns.queries.:`Array(JSON)`, 1)), 'rrtype') AS rrtype,
       coalesce(payload.dns.rcode.:String, '') AS rcode, count() AS n
FROM netsec.eve
WHERE event_type = 'dns' AND ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Suricata TLS handshakes, per hour, pair, SNI and client fingerprint.
CREATE TABLE IF NOT EXISTS netsec.eve_tls_hourly
(
    hour      DateTime('UTC'),
    src_ip    IPv6,
    dest_ip   IPv6,
    dest_port UInt16,
    sni       String,
    ja4       LowCardinality(String),
    version   LowCardinality(String),
    n         UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, src_ip, sni, dest_ip, dest_port, ja4, version);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.eve_tls_hourly_mv TO netsec.eve_tls_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, src_ip, dest_ip, dest_port, tls_sni AS sni,
       coalesce(payload.tls.ja4.:String, '') AS ja4, coalesce(payload.tls.version.:String, '') AS version,
       count() AS n
FROM netsec.eve
WHERE event_type = 'tls' AND ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Suricata plaintext HTTP requests, per hour, pair, host and user agent.
CREATE TABLE IF NOT EXISTS netsec.eve_http_hourly
(
    hour       DateTime('UTC'),
    src_ip     IPv6,
    dest_ip    IPv6,
    dest_port  UInt16,
    hostname   String,
    user_agent String,
    n          UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, src_ip, hostname, dest_ip, dest_port, user_agent);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.eve_http_hourly_mv TO netsec.eve_http_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, src_ip, dest_ip, dest_port, http_hostname AS hostname,
       coalesce(payload.http.http_user_agent.:String, '') AS user_agent, count() AS n
FROM netsec.eve
WHERE event_type = 'http' AND ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Suricata SSH sessions, per hour, pair and software versions.
CREATE TABLE IF NOT EXISTS netsec.eve_ssh_hourly
(
    hour            DateTime('UTC'),
    src_ip          IPv6,
    dest_ip         IPv6,
    dest_port       UInt16,
    client_software LowCardinality(String),
    server_software LowCardinality(String),
    n               UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, src_ip, dest_ip, dest_port, client_software, server_software);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.eve_ssh_hourly_mv TO netsec.eve_ssh_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, src_ip, dest_ip, dest_port,
       coalesce(payload.ssh.client.software_version.:String, '') AS client_software,
       coalesce(payload.ssh.server.software_version.:String, '') AS server_software,
       count() AS n
FROM netsec.eve
WHERE event_type = 'ssh' AND ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- HAProxy mail connections, per hour, client, port and termination state.
CREATE TABLE IF NOT EXISTS netsec.haproxy_hourly
(
    hour          DateTime('UTC'),
    client_ip     IPv6,
    frontend_port UInt16,
    termination   LowCardinality(String),
    connections   UInt64,
    bytes_in      UInt64,
    bytes_out     UInt64
)
ENGINE = SummingMergeTree((connections, bytes_in, bytes_out))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, client_ip, frontend_port, termination);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.haproxy_hourly_mv TO netsec.haproxy_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, client_ip, frontend_port, termination,
       count() AS connections, sum(bytes_in) AS bytes_in, sum(bytes_out) AS bytes_out
FROM netsec.haproxy
WHERE ts >= toDateTime64('2026-11-11 12:05:00', 3, 'UTC')
GROUP BY ALL;

-- Pod DNS lookups, per hour, pod address and name.
CREATE TABLE IF NOT EXISTS netsec.dns_queries_hourly
(
    hour      DateTime('UTC'),
    client_ip IPv6,
    qname     String,
    qtype     LowCardinality(String),
    rcode     LowCardinality(String),
    n         UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, client_ip, qname, qtype, rcode);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.dns_queries_hourly_mv TO netsec.dns_queries_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, client_ip, qname, qtype, rcode, count() AS n
FROM netsec.dns_queries
WHERE ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Tetragon, per hour, namespace, binary and destination (pod names change, so
-- they are left out).
CREATE TABLE IF NOT EXISTS netsec.tetragon_hourly
(
    hour       DateTime('UTC'),
    node       LowCardinality(String),
    event_type LowCardinality(String),
    namespace  LowCardinality(String),
    binary     String,
    dst_ip     IPv6,
    dst_port   UInt16,
    n          UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, event_type, namespace, binary, dst_ip, dst_port, node);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.tetragon_hourly_mv TO netsec.tetragon_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, node, event_type, namespace, binary, dst_ip, dst_port, count() AS n
FROM netsec.tetragon
WHERE ts >= toDateTime64('2026-11-11 12:05:00', 6, 'UTC')
GROUP BY ALL;

-- Sofia DNS lookups. Technitium's query log (VLAN 10 and 20, pods through
-- CoreDNS, and the names AdGuard Home forwards to it) is copied from Postgres
-- technitium.dns_logs by the netsec-technitium CronJob (stacks/netsec,
-- files/technitium_pull.sql). Since 2026-12-26 AdGuard Home on the Flint
-- answers the home LAN, and the netsec-agh Deployment (files/agh_pull.py)
-- copies its in-memory query log here as instance 'agh', dlid 0, with
-- AdGuard's filtering reason (and rule or service) in reason. The only netsec
-- source for the home LAN and for VLAN 20 hosts, whose lookups never cross
-- OPNsense, and the only one that knows whether a lookup was blocked.
-- 365 days; Postgres keeps its own 90 days of Technitium rows for Grafana.
CREATE TABLE IF NOT EXISTS netsec.technitium
(
    ts           DateTime64(6, 'UTC') CODEC(Delta, ZSTD(1)),
    dlid         UInt64,
    instance     LowCardinality(String),
    server       LowCardinality(String),
    client_ip    IPv6,
    protocol     LowCardinality(String),
    response     LowCardinality(String),
    blocked      Bool,
    rcode        LowCardinality(String),
    qname        String,
    qtype        LowCardinality(String),
    response_rtt Float32,
    answer       String CODEC(ZSTD(3)),
    reason       LowCardinality(String) DEFAULT ''
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), client_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- Sofia lookups per hour, client and name. Fills on every insert: each of the
-- two writers inserts a lookup once (netsec-technitium by dlid, netsec-agh by
-- time, client, name and type), so no cutoff.
CREATE TABLE IF NOT EXISTS netsec.technitium_hourly
(
    hour      DateTime('UTC'),
    instance  LowCardinality(String),
    client_ip IPv6,
    qname     String,
    qtype     LowCardinality(String),
    rcode     LowCardinality(String),
    response  LowCardinality(String),
    n         UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, client_ip, qname, qtype, rcode, response, instance);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.technitium_hourly_mv TO netsec.technitium_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, instance, client_ip, qname, qtype, rcode, response, count() AS n
FROM netsec.technitium
GROUP BY ALL;

-- ===== netsec: London ========================================================
-- The London Flint's DPI agent (netifyd) and dnsmasq, posted by london-netify
-- (scripts/london-flint/london-netify.sh) to the netsec Vector's london source
-- (docs/architecture/london-site.md, "DPI"). Sofia's tables do not see London:
-- its traffic leaves through its own ISP. mac is the device's real MAC, which
-- names a device across its rotating IPv6 addresses; london_dns has addresses
-- only, matched to a MAC through london_flows or london_apps.

-- One row per connection, when netifyd has classified it. 365 days.
CREATE TABLE IF NOT EXISTS netsec.london_flows
(
    ts          DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    digest      String CODEC(ZSTD(1)),
    mac         LowCardinality(String),
    ip          IPv6,
    port        UInt16,
    other_ip    IPv6,
    other_port  UInt16,
    other_type  LowCardinality(String),
    ip_version  UInt8,
    ip_protocol UInt8,
    origin      Bool,
    proto       LowCardinality(String),
    app         LowCardinality(String),
    host        String CODEC(ZSTD(3)),
    dns_host    String CODEC(ZSTD(3)),
    sni         String CODEC(ZSTD(3)),
    ja4         LowCardinality(String),
    risk        UInt32,
    iface       LowCardinality(String)
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), mac, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- A connection's totals when netifyd stops tracking it (closed or expired),
-- joined to london_flows on digest. 365 days.
CREATE TABLE IF NOT EXISTS netsec.london_flow_ends
(
    ts            DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    digest        String CODEC(ZSTD(1)),
    reason        LowCardinality(String),
    total_bytes   UInt64 CODEC(T64, ZSTD(1)),
    total_packets UInt64 CODEC(T64, ZSTD(1)),
    local_bytes   UInt64 CODEC(T64, ZSTD(1)),
    other_bytes   UInt64 CODEC(T64, ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), digest)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- Bytes per device and app for each 15 s interval (GL's aggregator). 365 days.
CREATE TABLE IF NOT EXISTS netsec.london_apps
(
    ts          DateTime('UTC') CODEC(Delta, ZSTD(1)),
    mac         LowCardinality(String),
    ip          IPv6,
    app         LowCardinality(String),
    protocol_id UInt16,
    upload      UInt64 CODEC(T64, ZSTD(1)),
    download    UInt64 CODEC(T64, ZSTD(1)),
    packets     UInt64 CODEC(T64, ZSTD(1))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), mac, app, ts)
TTL ts + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- dnsmasq's lookup lines: kind query (with qtype), reply, cached, config or
-- error. The lines of one lookup share serial, client_ip and client_port;
-- AdGuard's blocks are answers 0.0.0.0 and ::. 365 days.
CREATE TABLE IF NOT EXISTS netsec.london_dns
(
    ts          DateTime64(3, 'UTC') CODEC(Delta, ZSTD(1)),
    serial      UInt32,
    client_ip   IPv6,
    client_port UInt16,
    kind        LowCardinality(String),
    qtype       LowCardinality(String),
    name        String,
    answer      String CODEC(ZSTD(3))
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (toStartOfHour(ts), client_ip, ts)
TTL toDateTime(ts) + INTERVAL 365 DAY DELETE
SETTINGS ttl_only_drop_parts = 1;

-- London rollups, kept forever and backed up like the other *_hourly tables.
-- They fill on every insert: london-netify is the only writer.

-- Bytes per hour, device and app.
CREATE TABLE IF NOT EXISTS netsec.london_apps_hourly
(
    hour     DateTime('UTC'),
    mac      LowCardinality(String),
    app      LowCardinality(String),
    upload   UInt64,
    download UInt64,
    packets  UInt64
)
ENGINE = SummingMergeTree((upload, download, packets))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, mac, app);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.london_apps_hourly_mv TO netsec.london_apps_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, mac, app, sum(upload) AS upload, sum(download) AS download, sum(packets) AS packets
FROM netsec.london_apps
GROUP BY ALL;

-- Connections per hour, device, app and server name (the SNI, else the
-- HTTP host or the name dnsmasq resolved for the address).
CREATE TABLE IF NOT EXISTS netsec.london_flows_hourly
(
    hour       DateTime('UTC'),
    mac        LowCardinality(String),
    app        LowCardinality(String),
    proto      LowCardinality(String),
    server     String,
    other_port UInt16,
    n          UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, mac, app, server, proto, other_port);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.london_flows_hourly_mv TO netsec.london_flows_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, mac, app, proto,
       multiIf(sni != '', sni, host != '', host, dns_host) AS server, other_port, count() AS n
FROM netsec.london_flows
GROUP BY ALL;

-- Lookups per hour, client address and name.
CREATE TABLE IF NOT EXISTS netsec.london_dns_hourly
(
    hour      DateTime('UTC'),
    client_ip IPv6,
    name      String,
    qtype     LowCardinality(String),
    n         UInt64
)
ENGINE = SummingMergeTree((n))
PARTITION BY toYYYYMMDD(hour)
ORDER BY (hour, client_ip, name, qtype);

CREATE MATERIALIZED VIEW IF NOT EXISTS netsec.london_dns_hourly_mv TO netsec.london_dns_hourly
DEFINER = default SQL SECURITY DEFINER
AS
SELECT toStartOfHour(ts) AS hour, client_ip, name, qtype, count() AS n
FROM netsec.london_dns
WHERE kind = 'query'
GROUP BY ALL;

-- Device name and owner for a MAC, from the device registry (stacks/wifi,
-- GET /api/registry/macs.tsv, logs.resolve-at-query): only MACs of devices
-- with a name or an owner, empty fields when one is absent. Resolved at query
-- time, so a rename shows in old rows too, e.g.
--   dictGet('netsec.devices_by_mac', 'device', mac) on netsec.london_*.
-- The URL and the bearer token come from the named collection wifi_registry
-- (config.xml), never from this DDL. Reloaded every 4 to 6 minutes; a failed
-- reload keeps the last good copy.
CREATE DICTIONARY IF NOT EXISTS netsec.devices_by_mac
(
    mac    String,
    device String,
    owner  String
)
PRIMARY KEY mac
SOURCE(HTTP(NAME wifi_registry))
LIFETIME(MIN 240 MAX 360)
LAYOUT(COMPLEX_KEY_HASHED());

-- ===== langfuse =============================================================
-- The Session viewer (Langfuse, stacks/langfuse, ADR-0057, spec 006). Langfuse
-- owns every table here: its migrations create and change them as the langfuse
-- user (users.xml), which can reach nothing outside this database. Only the
-- empty database is made by hand, as default, before Langfuse first starts.
-- The nightly snapshot (snapshot.sh) saves this database too since
-- 2026-12-26 (ADR-0063, store.backed-up).
CREATE DATABASE IF NOT EXISTS langfuse;
