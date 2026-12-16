"""SQL persistence, migrations, starter seed, parameterized queries, and JSON payloads
for `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    Outcome,
    PreparedMemory,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema import JsonWriter, SchemaIssue
from effect_sql import (
    MigrationStep,
    OneShotStatement,
    SqlBatch,
    SqlError,
    SqlMigrator,
    SqlRowSet,
    StatementBuilder,
)
from mer import (
    HttpError,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    MerEnv,
    MerError,
    MerJsonWritable,
    mer_on_memory_error,
)

comptime CmsEnv = MerEnv[MER_EXT_SQL | MER_EXT_WEB_SECURITY]
comptime CMS_MIGRATION_JOURNAL: StaticString = StaticString("_cms_migrations")
comptime CMS_MAX_SLUG_BYTES: Int = 64
comptime CMS_DASHBOARD_RECENT_LIMIT: Int = 6
comptime CMS_STREAM_FEED_LIMIT: Int = 10
comptime _SELECT_NODE_COLS: StaticString = (
    "SELECT id, parent_id, slug, kind, title, summary, body_md, acl_preset,"
    " published, current_rev, author, updated_at FROM cms_nodes "
)


@fieldwise_init
struct CmsNode(Copyable, Movable, UnsafeAuditedCapture):
    var id: Int64
    var parent_id: Int64
    var slug: String
    var kind: String
    var title: String
    var summary: String
    var body_md: String
    var acl_preset: String
    var published: Bool
    var current_rev: Int64
    var author: String
    var updated_at: String

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct CmsRevision(Copyable, Movable, UnsafeAuditedCapture):
    var id: Int64
    var node_id: Int64
    var rev_num: Int64
    var title: String
    var body_md: String
    var author: String
    var note: String
    var created_at: String

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct CmsRecentRev(Copyable, Movable, UnsafeAuditedCapture):
    var node_id: Int64
    var slug: String
    var node_title: String
    var node_path: String
    var rev_num: Int64
    var author: String
    var note: String
    var created_at: String

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct CmsSearchHit(Copyable, Movable, UnsafeAuditedCapture):
    var node: CmsNode
    var path: String

    @staticmethod
    def audit_capture():
        CmsNode.audit_capture()


@fieldwise_init
struct CmsPageJson(Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture):
    var node: CmsNode
    var path: String
    var virtual_root: String
    var site_name: String

    @staticmethod
    def audit_capture():
        CmsNode.audit_capture()

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("id"))
        w.i64(self.node.id)
        w.property(StringSpan("parent_id"))
        if self.node.parent_id == Int64(0):
            w.null()
        else:
            w.i64(self.node.parent_id)
        w.property(StringSpan("slug"))
        w.string(StringSpan(self.node.slug))
        w.property(StringSpan("path"))
        w.string(StringSpan(self.path))
        w.property(StringSpan("kind"))
        w.string(StringSpan(self.node.kind))
        w.property(StringSpan("title"))
        w.string(StringSpan(self.node.title))
        w.property(StringSpan("summary"))
        w.string(StringSpan(self.node.summary))
        w.property(StringSpan("body_md"))
        w.string(StringSpan(self.node.body_md))
        w.property(StringSpan("acl_preset"))
        w.string(StringSpan(self.node.acl_preset))
        w.property(StringSpan("published"))
        w.boolean(self.node.published)
        w.property(StringSpan("revision"))
        w.i64(self.node.current_rev)
        w.property(StringSpan("author"))
        w.string(StringSpan(self.node.author))
        w.property(StringSpan("updated_at"))
        w.string(StringSpan(self.node.updated_at))
        w.property(StringSpan("virtual_root"))
        w.string(StringSpan(self.virtual_root))
        w.property(StringSpan("site_name"))
        w.string(StringSpan(self.site_name))
        w.end_object()


@fieldwise_init
struct CmsSearchJson(Copyable, MerJsonWritable, Movable, UnsafeAuditedCapture):
    var query: String
    var hits: List[CmsSearchHit]

    @staticmethod
    def audit_capture():
        CmsSearchHit.audit_capture()

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("query"))
        w.string(StringSpan(self.query))
        w.property(StringSpan("total"))
        w.i64(Int64(len(self.hits)))
        w.property(StringSpan("items"))
        w.begin_array()
        for i in range(len(self.hits)):
            ref hit = self.hits[i]
            w.begin_object()
            w.property(StringSpan("id"))
            w.i64(hit.node.id)
            w.property(StringSpan("slug"))
            w.string(StringSpan(hit.node.slug))
            w.property(StringSpan("path"))
            w.string(StringSpan(hit.path))
            w.property(StringSpan("kind"))
            w.string(StringSpan(hit.node.kind))
            w.property(StringSpan("title"))
            w.string(StringSpan(hit.node.title))
            w.property(StringSpan("summary"))
            w.string(StringSpan(hit.node.summary))
            w.property(StringSpan("acl_preset"))
            w.string(StringSpan(hit.node.acl_preset))
            w.property(StringSpan("revision"))
            w.i64(hit.node.current_rev)
            w.property(StringSpan("author"))
            w.string(StringSpan(hit.node.author))
            w.end_object()
        w.end_array()
        w.end_object()


def is_valid_slug(slug: String) -> Bool:
    var raw = slug.as_bytes()
    var n = len(raw)
    if n == 0 or n > CMS_MAX_SLUG_BYTES:
        return False
    for i in range(n):
        var c = raw[i]
        var lo = c >= UInt8(ord("a")) and c <= UInt8(ord("z"))
        var di = c >= UInt8(ord("0")) and c <= UInt8(ord("9"))
        var sp = c == UInt8(ord("-")) or c == UInt8(ord("_"))
        if (i == 0 and not (lo or di)) or not (lo or di or sp):
            return False
    return True


def is_valid_kind(kind: String) -> Bool:
    return kind == "folder" or kind == "page"


def is_valid_acl_preset(preset: String) -> Bool:
    return preset == "public" or preset == "members" or preset == "admin_only"


def find_node_by_id(
    node_id: Int64, all_nodes: List[CmsNode]
) -> Optional[CmsNode]:
    for i in range(len(all_nodes)):
        if all_nodes[i].id == node_id:
            return all_nodes[i].copy()
    return None


def find_child_by_slug(
    parent_id: Int64, slug: String, all_nodes: List[CmsNode]
) -> Optional[CmsNode]:
    for i in range(len(all_nodes)):
        if all_nodes[i].parent_id == parent_id and all_nodes[i].slug == slug:
            return all_nodes[i].copy()
    return None


def list_children_of(
    parent_id: Int64, all_nodes: List[CmsNode]
) -> List[CmsNode]:
    var out = List[CmsNode]()
    for i in range(len(all_nodes)):
        if all_nodes[i].parent_id == parent_id:
            out.append(all_nodes[i].copy())
    return out^


def build_node_lineage(
    node_id: Int64, all_nodes: List[CmsNode]
) -> List[CmsNode]:
    var rev = List[CmsNode]()
    var cur = node_id
    var steps = 0
    while cur != Int64(0) and steps <= len(all_nodes):
        steps += 1
        var found = find_node_by_id(cur, all_nodes)
        guard case .some(ref n) = found else:
            break
        rev.append(n.copy())
        cur = n.parent_id
    var out = List[CmsNode](capacity=len(rev))
    var k = len(rev)
    while k > 0:
        k -= 1
        out.append(rev[k].copy())
    return out^


def cms_on_sql_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def sql_err_to_mer(cap: NoneType, var err: SqlError) -> MerError[NoneType]:
    _ = cap
    return MerError[NoneType].http(
        HttpError.internal_server_error(String("SQL error: ") + String(err))
    )


def cms_sql_construction(
    mem: PreparedMemory,
) raises MemoryError -> EffectConstruction[SqlError, CmsEnv]:
    return EffectConstruction[SqlError, CmsEnv](mem.try_clone(), cms_on_sql_mem)


def lift_sql_effect[
    A: Movable & Deinitable
](
    var eff: Effect[A, SqlError, CmsEnv],
    mer_c: EffectConstruction[MerError[NoneType], CmsEnv],
) -> Effect[A, MerError[NoneType], CmsEnv]:
    return eff^.map_error_with_storage[
        NoneType, MerError[NoneType], sql_err_to_mer
    ](mer_c, NoneType())


def build_cms_migration_steps() -> List[MigrationStep]:
    var steps = List[MigrationStep](capacity=2)
    steps.append(
        MigrationStep(
            Int64(1),
            String("create_cms_nodes"),
            String(
                "CREATE TABLE IF NOT EXISTS cms_nodes (id INTEGER PRIMARY KEY"
                " AUTOINCREMENT, parent_id INTEGER REFERENCES cms_nodes(id) ON"
                " DELETE CASCADE, slug TEXT NOT NULL, kind TEXT NOT NULL CHECK"
                " (kind IN ('folder', 'page')), title TEXT NOT NULL, summary"
                " TEXT NOT NULL DEFAULT '', body_md TEXT NOT NULL DEFAULT '',"
                " acl_preset TEXT NOT NULL DEFAULT 'public' CHECK (acl_preset"
                " IN ('public', 'members', 'admin_only')), published INTEGER"
                " NOT NULL DEFAULT 1, current_rev INTEGER NOT NULL DEFAULT 1,"
                " author TEXT NOT NULL DEFAULT 'system', updated_at TEXT NOT"
                " NULL DEFAULT CURRENT_TIMESTAMP, UNIQUE(parent_id, slug));"
            ),
            String("DROP TABLE IF EXISTS cms_nodes;"),
        )
    )
    steps.append(
        MigrationStep(
            Int64(2),
            String("create_cms_revisions"),
            String(
                "CREATE TABLE IF NOT EXISTS cms_revisions (id INTEGER PRIMARY"
                " KEY AUTOINCREMENT, node_id INTEGER NOT NULL REFERENCES"
                " cms_nodes(id) ON DELETE CASCADE, rev_num INTEGER NOT NULL,"
                " title TEXT NOT NULL, body_md TEXT NOT NULL, author TEXT NOT"
                " NULL, note TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL"
                " DEFAULT CURRENT_TIMESTAMP, UNIQUE(node_id, rev_num));"
            ),
            String("DROP TABLE IF EXISTS cms_revisions;"),
        )
    )
    return steps^


def _push_rev_insert(
    mut batch: SqlBatch,
    node_id: Int64,
    rev_num: Int64,
    title: String,
    body_md: String,
    author: String,
    note: String,
) raises SqlError:
    var rs = StatementBuilder()
    rs.text(
        "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author,"
        " note, created_at) VALUES ("
    )
    rs.param_i64(node_id)
    rs.text(", ")
    rs.param_i64(rev_num)
    rs.text(", ")
    rs.param_text(title.copy())
    rs.text(", ")
    rs.param_text(body_md.copy())
    rs.text(", ")
    rs.param_text(author.copy())
    rs.text(", ")
    rs.param_text(note.copy())
    rs.text(", CURRENT_TIMESTAMP)")
    batch.push(rs^.finish())


def _push_seed_node(
    mut batch: SqlBatch,
    node_id: Int64,
    parent_id: Int64,
    slug: StaticString,
    kind: StaticString,
    title: StaticString,
    summary: StaticString,
    body_md: StaticString,
    acl_preset: StaticString,
    author: StaticString,
) raises SqlError:
    var ns = StatementBuilder()
    ns.text(
        "INSERT INTO cms_nodes (id, parent_id, slug, kind, title, summary,"
        " body_md, acl_preset, published, current_rev, author, updated_at)"
        " VALUES ("
    )
    ns.param_i64(node_id)
    ns.text(", ")
    if parent_id == Int64(0):
        ns.param_null()
    else:
        ns.param_i64(parent_id)
    ns.text(", ")
    ns.param_text_static(slug)
    ns.text(", ")
    ns.param_text_static(kind)
    ns.text(", ")
    ns.param_text_static(title)
    ns.text(", ")
    ns.param_text_static(summary)
    ns.text(", ")
    ns.param_text_static(body_md)
    ns.text(", ")
    ns.param_text_static(acl_preset)
    ns.text(", 1, 1, ")
    ns.param_text_static(author)
    ns.text(", CURRENT_TIMESTAMP)")
    batch.push(ns^.finish())
    _push_rev_insert(
        batch,
        node_id,
        Int64(1),
        String(title),
        String(body_md),
        String(author),
        String("Initial starter seed"),
    )


def build_starter_seed_batch() raises SqlError -> SqlBatch:
    var b = SqlBatch()
    _push_seed_node(
        b,
        Int64(1),
        Int64(0),
        "docs",
        "folder",
        "Documentation",
        "Core manuals and regional architecture references.",
        (
            "# Documentation\n\nBrowse technical guides persisted in **Turso /"
            " SQLite** inside a bounded `Region[MerSqlSeg]` partition."
        ),
        "public",
        "admin",
    )
    _push_seed_node(
        b,
        Int64(2),
        Int64(0),
        "guides",
        "folder",
        "Guides",
        "Hands-on walkthroughs for Pyramid hybrid traversal and ACL security.",
        (
            "# Guides\n\nPractical recipes covering URL traversal, MultiView"
            " negotiation, and signed cookie sessions."
        ),
        "public",
        "editor",
    )
    _push_seed_node(
        b,
        Int64(3),
        Int64(0),
        "admin",
        "folder",
        "Administration",
        "Restricted operations folder protected by DENY_ALL + role:admin.",
        (
            "# Administration\n\nRestricted to `role:admin`. Guests, viewers,"
            " and editors receive `403 Forbidden`."
        ),
        "admin_only",
        "admin",
    )
    _push_seed_node(
        b,
        Int64(4),
        Int64(1),
        "getting-started",
        "page",
        "Getting Started",
        "Launch the SQL-backed Mer Traversal CMS and explore its workflows.",
        (
            "# Getting Started\n\nWelcome to **Mer Traversal CMS**, a"
            " hierarchical SQL-persisted wiki built on `@mpkgs/mer`.\n\n## Key"
            " Capabilities\n\n- Nested folders and pages traversed dynamically"
            " from `cms_nodes`\n- MultiView negotiation for `text/html`,"
            " `text/markdown`, and `application/json`\n- Immutable revision"
            " history with one-click restore in `cms_revisions`\n- HMAC-SHA256"
            " signed cookies with per-session CSRF protection\n\n```bash\nzig"
            " build && ./zig-out/bin/mer_traversal_cms --db-path wiki.db\n```"
        ),
        "public",
        "editor",
    )
    _push_seed_node(
        b,
        Int64(5),
        Int64(1),
        "architecture",
        "page",
        "Architecture & Memory Model",
        (
            "How 7 disjoint regional segments power zero-leak HTTP + SQL + Web"
            " Security."
        ),
        (
            "# Architecture & Memory Model\n\nEvery request runs inside a fixed"
            " consumer budget split across **7 disjoint segments**:\n\n- 5 core"
            " ASGI/Effect segments\n- `MerSqlSeg` for bounded Turso/SQLite"
            " queries and transactions\n- `MerWebSeg` for per-request CSP"
            " nonces and browser security headers\n\n> Zero global-heap escapes"
            " and `active_bytes=0` verified on clean shutdown."
        ),
        "public",
        "admin",
    )
    _push_seed_node(
        b,
        Int64(6),
        Int64(2),
        "traversal-acl",
        "page",
        "Hybrid Traversal & ACLs",
        "How SqlCmsRootFactory resolves /wiki/*traverse paths and ACE lineage.",
        (
            "# Hybrid Traversal & ACLs\n\nRoutes like `/wiki/*traverse` resolve"
            " path segments against `cms_nodes` and detect `@@view`"
            ' selectors:\n\n- `@@edit` requires `permission="edit"` (`editor`'
            " or `admin`)\n- `@@new` creates child folders or pages under the"
            " traversed node\n- `@@history` lists revisions and `@@restore`"
            " appends a restored head revision\n- `@@delete` requires"
            ' `permission="delete"` (`admin` via `ALL_PERMISSIONS`)'
        ),
        "public",
        "editor",
    )
    _push_seed_node(
        b,
        Int64(7),
        Int64(3),
        "settings",
        "page",
        "System Settings",
        "Admin-only configuration notes protected by child-to-root DENY_ALL.",
        (
            "# System Settings\n\nThis page inherits `admin_only`"
            " (`Allow(role:admin, ALL_PERMISSIONS)` + `DENY_ALL`).\n\n- Session"
            " cookie: `mer_cms_session` (HMAC-SHA256, `HttpOnly`,"
            " `SameSite=Lax`)\n- CSRF policy: synchronizer token verified in"
            " constant time\n- Static assets: Vite `.rodata` bundle served"
            " zero-copy at `/static/`"
        ),
        "admin_only",
        "admin",
    )
    return b^


struct _AfterMigrateCap(Movable, UnsafeAuditedCapture):
    var migrator: SqlMigrator

    @staticmethod
    def audit_capture():
        SqlMigrator.audit_capture()

    def __init__(out self, var migrator: SqlMigrator):
        self.migrator = migrator^


def _drop_u64_to_unit(cap: NoneType, var val: UInt64) -> NoneType:
    _ = cap
    _ = val
    return NoneType()


def _fail_unit(
    mut env: CmsEnv, var err: MerError[NoneType]
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    var mc: EffectConstruction[MerError[NoneType], CmsEnv]
    try:
        mc = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        NoneType, MerError[NoneType], CmsEnv
    ].from_result_once_with_storage(
        mc, Outcome[NoneType, MerError[NoneType]].failure(err^)
    )


def _after_seed_count(
    var cap: NoneType, var count: Int64, mut env: CmsEnv
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    _ = cap
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    if count > Int64(0):
        return Effect[
            NoneType, MerError[NoneType], CmsEnv
        ].from_result_once_with_storage(
            mer_c, Outcome[NoneType, MerError[NoneType]].success(NoneType())
        )
    var batch: SqlBatch
    try:
        batch = build_starter_seed_batch()
    except sql_err:
        return _fail_unit(env, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().batch(sql_c, batch^), mer_c
    ).map_with_storage[NoneType, NoneType, _drop_u64_to_unit](mer_c, NoneType())


def _after_migrate_up(
    var cap: _AfterMigrateCap, var applied: UInt64, mut env: CmsEnv
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    _ = applied
    _ = cap^
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt: OneShotStatement
    try:
        stmt = OneShotStatement.static_sql("SELECT COUNT(*) FROM cms_nodes")
    except sql_err:
        return _fail_unit(env, sql_err_to_mer(NoneType(), sql_err^))
    return lift_sql_effect(
        env.sql_client().scalar_i64(sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[NoneType, NoneType, _after_seed_count](
        mer_c, NoneType()
    )


def cms_startup_seed_effect(
    mut env: CmsEnv,
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    var mer_c: EffectConstruction[MerError[NoneType], CmsEnv]
    var sql_c: EffectConstruction[SqlError, CmsEnv]
    try:
        mer_c = EffectConstruction[MerError[NoneType], CmsEnv](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction(env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], CmsEnv].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var migrator: SqlMigrator
    try:
        migrator = SqlMigrator.create(
            env.sql_client(), CMS_MIGRATION_JOURNAL, build_cms_migration_steps()
        )
    except sql_err:
        return _fail_unit(env, sql_err_to_mer(NoneType(), sql_err^))
    var mig_eff = lift_sql_effect(migrator.migrate_up(sql_c), mer_c)
    return mig_eff^.flat_map_once_with_storage[
        _AfterMigrateCap, NoneType, _after_migrate_up
    ](mer_c, _AfterMigrateCap(migrator^))


def stmt_list_all_nodes() raises SqlError -> OneShotStatement:
    return OneShotStatement.static_sql(
        "SELECT id, parent_id, slug, kind, title, summary, body_md, acl_preset,"
        " published, current_rev, author, updated_at FROM cms_nodes ORDER BY"
        " kind ASC, slug ASC"
    )


def stmt_revisions_for_node(node_id: Int64) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text(
        "SELECT id, node_id, rev_num, title, body_md, author, note, created_at"
        " FROM cms_revisions WHERE node_id = "
    )
    sb.param_i64(node_id)
    sb.text(" ORDER BY rev_num DESC")
    return sb^.finish()


def stmt_revision_by_num(
    node_id: Int64, rev_num: Int64
) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text(
        "SELECT id, node_id, rev_num, title, body_md, author, note, created_at"
        " FROM cms_revisions WHERE node_id = "
    )
    sb.param_i64(node_id)
    sb.text(" AND rev_num = ")
    sb.param_i64(rev_num)
    sb.text(" LIMIT 1")
    return sb^.finish()


def stmt_recent_revisions(limit: Int) raises SqlError -> OneShotStatement:
    var sb = StatementBuilder()
    sb.text(
        "SELECT r.node_id, n.slug, n.title, r.rev_num, r.author, r.note,"
        " r.created_at FROM cms_revisions r INNER JOIN cms_nodes n ON n.id ="
        " r.node_id ORDER BY r.id DESC LIMIT "
    )
    sb.param_i64(Int64(limit))
    return sb^.finish()


def stmt_search_nodes(query: String) raises SqlError -> OneShotStatement:
    var pat = String("%") + query + String("%")
    var sb = StatementBuilder()
    sb.text(_SELECT_NODE_COLS)
    sb.text("WHERE title LIKE ")
    sb.param_text(pat.copy())
    sb.text(" OR summary LIKE ")
    sb.param_text(pat.copy())
    sb.text(" OR body_md LIKE ")
    sb.param_text(pat.copy())
    sb.text(" OR slug LIKE ")
    sb.param_text(pat^)
    sb.text(" ORDER BY updated_at DESC, id DESC")
    return sb^.finish()


def decode_nodes(rows: SqlRowSet) raises SqlError -> List[CmsNode]:
    var n = rows.len()
    var out = List[CmsNode](capacity=n)
    for i in range(n):
        var r = rows.row(i)
        var pid = Int64(0) if r.is_null(1) else r.get_i64(1)
        out.append(
            CmsNode(
                r.get_i64(0),
                pid,
                String(r.get_text(2)),
                String(r.get_text(3)),
                String(r.get_text(4)),
                String(r.get_text(5)),
                String(r.get_text(6)),
                String(r.get_text(7)),
                r.get_i64(8) != Int64(0),
                r.get_i64(9),
                String(r.get_text(10)),
                String(r.get_text(11)),
            )
        )
    return out^


def decode_revisions(rows: SqlRowSet) raises SqlError -> List[CmsRevision]:
    var n = rows.len()
    var out = List[CmsRevision](capacity=n)
    for i in range(n):
        var r = rows.row(i)
        out.append(
            CmsRevision(
                r.get_i64(0),
                r.get_i64(1),
                r.get_i64(2),
                String(r.get_text(3)),
                String(r.get_text(4)),
                String(r.get_text(5)),
                String(r.get_text(6)),
                String(r.get_text(7)),
            )
        )
    return out^


def decode_recent_revisions(
    rows: SqlRowSet,
) raises SqlError -> List[CmsRecentRev]:
    var n = rows.len()
    var out = List[CmsRecentRev](capacity=n)
    for i in range(n):
        var r = rows.row(i)
        out.append(
            CmsRecentRev(
                r.get_i64(0),
                String(r.get_text(1)),
                String(r.get_text(2)),
                String(""),
                r.get_i64(3),
                String(r.get_text(4)),
                String(r.get_text(5)),
                String(r.get_text(6)),
            )
        )
    return out^


def build_create_node_batch(
    parent_id: Int64,
    slug: String,
    kind: String,
    title: String,
    summary: String,
    body_md: String,
    acl_preset: String,
    published: Bool,
    author: String,
    note: String,
) raises SqlError -> SqlBatch:
    var batch = SqlBatch()
    var ins = StatementBuilder()
    ins.text(
        "INSERT INTO cms_nodes (parent_id, slug, kind, title, summary, body_md,"
        " acl_preset, published, current_rev, author, updated_at) VALUES ("
    )
    if parent_id == Int64(0):
        ins.param_null()
    else:
        ins.param_i64(parent_id)
    ins.text(", ")
    ins.param_text(slug.copy())
    ins.text(", ")
    ins.param_text(kind.copy())
    ins.text(", ")
    ins.param_text(title.copy())
    ins.text(", ")
    ins.param_text(summary.copy())
    ins.text(", ")
    ins.param_text(body_md.copy())
    ins.text(", ")
    ins.param_text(acl_preset.copy())
    ins.text(", ")
    ins.param_i64(Int64(1) if published else Int64(0))
    ins.text(", 1, ")
    ins.param_text(author.copy())
    ins.text(", CURRENT_TIMESTAMP)")
    batch.push(ins^.finish())

    var rev = StatementBuilder()
    rev.text(
        "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author,"
        " note, created_at) SELECT id, 1, "
    )
    rev.param_text(title.copy())
    rev.text(", ")
    rev.param_text(body_md.copy())
    rev.text(", ")
    rev.param_text(author.copy())
    rev.text(", ")
    rev.param_text(note.copy())
    rev.text(", CURRENT_TIMESTAMP FROM cms_nodes WHERE ")
    if parent_id == Int64(0):
        rev.text("parent_id IS NULL AND slug = ")
        rev.param_text(slug.copy())
    else:
        rev.text("parent_id = ")
        rev.param_i64(parent_id)
        rev.text(" AND slug = ")
        rev.param_text(slug.copy())
    batch.push(rev^.finish())
    return batch^


def build_update_node_batch(
    node_id: Int64,
    next_rev: Int64,
    title: String,
    summary: String,
    body_md: String,
    acl_preset: String,
    published: Bool,
    author: String,
    note: String,
) raises SqlError -> SqlBatch:
    var batch = SqlBatch()
    var upd = StatementBuilder()
    upd.text("UPDATE cms_nodes SET title = ")
    upd.param_text(title.copy())
    upd.text(", summary = ")
    upd.param_text(summary.copy())
    upd.text(", body_md = ")
    upd.param_text(body_md.copy())
    upd.text(", acl_preset = ")
    upd.param_text(acl_preset.copy())
    upd.text(", published = ")
    upd.param_i64(Int64(1) if published else Int64(0))
    upd.text(", current_rev = ")
    upd.param_i64(next_rev)
    upd.text(", author = ")
    upd.param_text(author.copy())
    upd.text(", updated_at = CURRENT_TIMESTAMP WHERE id = ")
    upd.param_i64(node_id)
    batch.push(upd^.finish())
    _push_rev_insert(batch, node_id, next_rev, title, body_md, author, note)
    return batch^


def build_restore_revision_batch(
    node_id: Int64,
    next_rev: Int64,
    title: String,
    body_md: String,
    author: String,
    source_rev: Int64,
) raises SqlError -> SqlBatch:
    var batch = SqlBatch()
    var upd = StatementBuilder()
    upd.text("UPDATE cms_nodes SET title = ")
    upd.param_text(title.copy())
    upd.text(", body_md = ")
    upd.param_text(body_md.copy())
    upd.text(", current_rev = ")
    upd.param_i64(next_rev)
    upd.text(", author = ")
    upd.param_text(author.copy())
    upd.text(", updated_at = CURRENT_TIMESTAMP WHERE id = ")
    upd.param_i64(node_id)
    batch.push(upd^.finish())
    _push_rev_insert(
        batch,
        node_id,
        next_rev,
        title,
        body_md,
        author,
        String("Restored from rev #") + String(source_rev),
    )
    return batch^


def _collect_subtree_ids_postorder(
    root_id: Int64, all_nodes: List[CmsNode], mut out: List[Int64]
):
    for i in range(len(all_nodes)):
        if all_nodes[i].parent_id == root_id:
            _collect_subtree_ids_postorder(all_nodes[i].id, all_nodes, out)
    out.append(root_id)


def build_delete_subtree_batch(
    node_id: Int64, all_nodes: List[CmsNode]
) raises SqlError -> SqlBatch:
    var ids = List[Int64]()
    _collect_subtree_ids_postorder(node_id, all_nodes, ids)
    var batch = SqlBatch()
    for i in range(len(ids)):
        var dr = StatementBuilder()
        dr.text("DELETE FROM cms_revisions WHERE node_id = ")
        dr.param_i64(ids[i])
        batch.push(dr^.finish())
    for i in range(len(ids)):
        var dn = StatementBuilder()
        dn.text("DELETE FROM cms_nodes WHERE id = ")
        dn.param_i64(ids[i])
        batch.push(dn^.finish())
    return batch^
