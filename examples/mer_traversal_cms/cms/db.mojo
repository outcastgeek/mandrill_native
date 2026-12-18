"""Turso MVCC SQL persistence, compile-time verified `SqlSchema` + `StaticMigrationCatalog`,
`CmsRetryPolicy` + `CmsTmPolicy`, identity RBAC bootstrap, starter seed, and JSON payloads
for `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema import JsonWriter, SchemaIssue
from effect_sql import (
    Cols,
    HasSqlClient,
    HasSqlMemory,
    HasSqlTokioRuntime,
    MigrationStep,
    OneShotStatement,
    SQL_INT64,
    SQL_TEXT,
    SqlBatch,
    SqlCol,
    SqlError,
    SqlMigrator,
    SqlRowSet,
    SqlSchema,
    SqlTransactionMode,
    SqlVerificationQuery,
    StaticMigrationCatalog,
    StaticMigrationStep,
    checked_raw_sql,
    verify_migrations_comptime,
    verify_schema_query_comptime,
)
from effect_server_identity import (
    BootstrapPlan,
    HasIdentity,
    HasIdentityMemory,
    IdentityBootstrapHandle,
    IdentityError,
    identity_migration_step,
)
from mer import (
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    MerEnv,
    MerError,
    MerJsonWritable,
    MerRequest,
    MerResponse,
    MerRetryPolicy,
    MerTmPolicy,
    mer_on_memory_error,
)

comptime CMS_EXTENSIONS: UInt32 = (
    MER_EXT_SQL
    | MER_EXT_IDENTITY
    | MER_EXT_IDENTITY_SQL
    | MER_EXT_WEB_SECURITY
)
comptime CmsEnv = MerEnv[CMS_EXTENSIONS]
comptime CMS_MIGRATION_JOURNAL: StaticString = StaticString("_sqlx_migrations")
# Versions 202610090002..202610090003 strictly follow `identity_migration_step()` (202610090001).
comptime CMS_NODES_MIGRATION_VERSION: Int64 = Int64(202610090002)
comptime CMS_REVISIONS_MIGRATION_VERSION: Int64 = Int64(202610090003)

comptime CMS_MAX_SLUG_BYTES: Int = 64
comptime CMS_DASHBOARD_RECENT_LIMIT: Int = 6
comptime CMS_STREAM_FEED_LIMIT: Int = 10

# Starter demo account credentials satisfying `identity_rs` `DefaultPasswordValidator`
# (uppercase, lowercase, digit, non-alphanumeric, length >= 6).
comptime CMS_DEMO_VIEWER_USER: StaticString = StaticString("viewer")
comptime CMS_DEMO_VIEWER_PASS: StaticString = StaticString("Viewer-Demo-1!")
comptime CMS_DEMO_EDITOR_USER: StaticString = StaticString("editor")
comptime CMS_DEMO_EDITOR_PASS: StaticString = StaticString("Editor-Demo-1!")
comptime CMS_DEMO_ADMIN_USER: StaticString = StaticString("admin")
comptime CMS_DEMO_ADMIN_PASS: StaticString = StaticString("Admin-Demo-1!")


# ---------------------------------------------------------------------------
# 1. Unified `_sqlx_migrations` Catalog & Compile-Time Turso Verification
# ---------------------------------------------------------------------------

comptime _CMS_NODES_UP_SQL: StaticString = StaticString(
    "CREATE TABLE IF NOT EXISTS cms_nodes ("
    "id INTEGER PRIMARY KEY AUTOINCREMENT, "
    "parent_id INTEGER REFERENCES cms_nodes(id) ON DELETE CASCADE, "
    "slug TEXT NOT NULL, "
    "kind TEXT NOT NULL CHECK (kind IN ('folder', 'page')), "
    "title TEXT NOT NULL, "
    "summary TEXT NOT NULL DEFAULT '', "
    "body_md TEXT NOT NULL DEFAULT '', "
    "acl_preset TEXT NOT NULL DEFAULT 'public' "
    "CHECK (acl_preset IN ('public', 'members', 'admin_only')), "
    "published INTEGER NOT NULL DEFAULT 1, "
    "current_rev INTEGER NOT NULL DEFAULT 1, "
    "author TEXT NOT NULL DEFAULT 'system', "
    "updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "
    "UNIQUE(parent_id, slug)"
    ");"
)

comptime _CMS_NODES_DOWN_SQL: StaticString = StaticString(
    "DROP TABLE IF EXISTS cms_nodes;"
)

comptime _CMS_REVISIONS_UP_SQL: StaticString = StaticString(
    "CREATE TABLE IF NOT EXISTS cms_revisions ("
    "id INTEGER PRIMARY KEY AUTOINCREMENT, "
    "node_id INTEGER NOT NULL REFERENCES cms_nodes(id) ON DELETE CASCADE, "
    "rev_num INTEGER NOT NULL, "
    "title TEXT NOT NULL, "
    "body_md TEXT NOT NULL, "
    "author TEXT NOT NULL, "
    "note TEXT NOT NULL DEFAULT '', "
    "created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "
    "UNIQUE(node_id, rev_num)"
    ");"
)

comptime _CMS_REVISIONS_DOWN_SQL: StaticString = StaticString(
    "DROP TABLE IF EXISTS cms_revisions;"
)

comptime CMS_MIGRATIONS = StaticMigrationCatalog[
    StaticMigrationStep[
        CMS_NODES_MIGRATION_VERSION,
        "create_cms_nodes",
        _CMS_NODES_UP_SQL,
        _CMS_NODES_DOWN_SQL,
    ],
    StaticMigrationStep[
        CMS_REVISIONS_MIGRATION_VERSION,
        "create_cms_revisions",
        _CMS_REVISIONS_UP_SQL,
        _CMS_REVISIONS_DOWN_SQL,
    ],
]

comptime _CMS_MIGS_VERIFIED = verify_migrations_comptime[
    CMS_MIGRATIONS, verify_reversibility=True
]()

comptime CMS_SCHEMA = (
    SqlSchema()
    .table[
        "cms_nodes",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol[
            "parent_id",
            SQL_INT64,
            nullable=True,
            fk_table="cms_nodes",
            fk_col="id",
        ],
        SqlCol["slug", SQL_TEXT],
        SqlCol["kind", SQL_TEXT],
        SqlCol["title", SQL_TEXT],
        SqlCol["summary", SQL_TEXT],
        SqlCol["body_md", SQL_TEXT],
        SqlCol["acl_preset", SQL_TEXT],
        SqlCol["published", SQL_INT64],
        SqlCol["current_rev", SQL_INT64],
        SqlCol["author", SQL_TEXT],
        SqlCol["updated_at", SQL_TEXT],
    ]()
    .table[
        "cms_revisions",
        SqlCol["id", SQL_INT64, pk=True],
        SqlCol["node_id", SQL_INT64, fk_table="cms_nodes", fk_col="id"],
        SqlCol["rev_num", SQL_INT64],
        SqlCol["title", SQL_TEXT],
        SqlCol["body_md", SQL_TEXT],
        SqlCol["author", SQL_TEXT],
        SqlCol["note", SQL_TEXT],
        SqlCol["created_at", SQL_TEXT],
    ]()
)

# Compile-time Turso `describe()` verified schema & raw SQL queries
comptime CMS_Q_ALL_NODES = (
    CMS_SCHEMA.select[
        "cms_nodes",
        Cols[
            "id",
            "parent_id",
            "slug",
            "kind",
            "title",
            "summary",
            "body_md",
            "acl_preset",
            "published",
            "current_rev",
            "author",
            "updated_at",
        ],
    ]()
    .order_by["kind", desc=False]()
    .order_by["slug", desc=False]()
)

comptime CMS_Q_REVISIONS_FOR_NODE = (
    CMS_SCHEMA.select[
        "cms_revisions",
        Cols[
            "id",
            "node_id",
            "rev_num",
            "title",
            "body_md",
            "author",
            "note",
            "created_at",
        ],
    ]()
    .where_eq["node_id"]()
    .order_by["rev_num", desc=True]()
)

comptime CMS_Q_REVISION_BY_NUM = (
    CMS_SCHEMA.select[
        "cms_revisions",
        Cols[
            "id",
            "node_id",
            "rev_num",
            "title",
            "body_md",
            "author",
            "note",
            "created_at",
        ],
    ]()
    .where_eq["node_id"]()
    .where_eq["rev_num"]()
    .limit[1]()
)

comptime _CMS_Q_ALL_NODES_VERIFIED = verify_schema_query_comptime[
    CMS_MIGRATIONS, type_of(CMS_Q_ALL_NODES)
]()
comptime _CMS_Q_REVISIONS_VERIFIED = verify_schema_query_comptime[
    CMS_MIGRATIONS, type_of(CMS_Q_REVISIONS_FOR_NODE)
]()
comptime _CMS_Q_REV_BY_NUM_VERIFIED = verify_schema_query_comptime[
    CMS_MIGRATIONS, type_of(CMS_Q_REVISION_BY_NUM)
]()

comptime CMS_Q_COUNT_NODES = checked_raw_sql[
    CMS_MIGRATIONS,
    "SELECT COUNT(*) FROM cms_nodes",
    expected_params=0,
]()

comptime CMS_Q_RECENT_REVS = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "SELECT r.node_id, n.slug, n.title, r.rev_num, r.author, r.note,"
        " r.created_at FROM cms_revisions r INNER JOIN cms_nodes n ON n.id ="
        " r.node_id ORDER BY r.id DESC LIMIT ?"
    ),
    expected_params=1,
]()

comptime CMS_Q_SEARCH_NODES = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "SELECT id, parent_id, slug, kind, title, summary, body_md, acl_preset,"
        " published, current_rev, author, updated_at FROM cms_nodes WHERE title"
        " LIKE ? OR summary LIKE ? OR body_md LIKE ? OR slug LIKE ? ORDER BY"
        " updated_at DESC, id DESC"
    ),
    expected_params=4,
]()

comptime CMS_Q_INSERT_SEED_NODE = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "INSERT INTO cms_nodes (id, parent_id, slug, kind, title, summary,"
        " body_md, acl_preset, published, current_rev, author, updated_at)"
        " VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, 1, ?, CURRENT_TIMESTAMP)"
    ),
    expected_params=9,
]()

comptime CMS_Q_INSERT_NODE = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "INSERT INTO cms_nodes (parent_id, slug, kind, title, summary, body_md,"
        " acl_preset, published, current_rev, author, updated_at) VALUES (?,"
        " ?, ?, ?, ?, ?, ?, ?, 1, ?, CURRENT_TIMESTAMP)"
    ),
    expected_params=9,
]()

comptime CMS_Q_INSERT_REV = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author,"
        " note, created_at) VALUES (?, ?, ?, ?, ?, ?, CURRENT_TIMESTAMP)"
    ),
    expected_params=6,
]()

comptime CMS_Q_INSERT_REV_ROOT_SLUG = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author,"
        " note, created_at) SELECT id, 1, ?, ?, ?, ?, CURRENT_TIMESTAMP FROM"
        " cms_nodes WHERE parent_id IS NULL AND slug = ?"
    ),
    expected_params=5,
]()

comptime CMS_Q_INSERT_REV_CHILD_SLUG = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "INSERT INTO cms_revisions (node_id, rev_num, title, body_md, author,"
        " note, created_at) SELECT id, 1, ?, ?, ?, ?, CURRENT_TIMESTAMP FROM"
        " cms_nodes WHERE parent_id = ? AND slug = ?"
    ),
    expected_params=6,
]()

comptime CMS_Q_UPDATE_NODE = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "UPDATE cms_nodes SET title = ?, summary = ?, body_md = ?, acl_preset"
        " = ?, published = ?, current_rev = ?, author = ?, updated_at ="
        " CURRENT_TIMESTAMP WHERE id = ?"
    ),
    expected_params=8,
]()

comptime CMS_Q_RESTORE_NODE = checked_raw_sql[
    CMS_MIGRATIONS,
    (
        "UPDATE cms_nodes SET title = ?, body_md = ?, current_rev = ?, author"
        " = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?"
    ),
    expected_params=5,
]()

comptime CMS_Q_DELETE_REVS = checked_raw_sql[
    CMS_MIGRATIONS,
    "DELETE FROM cms_revisions WHERE node_id = ?",
    expected_params=1,
]()

comptime CMS_Q_DELETE_NODE = checked_raw_sql[
    CMS_MIGRATIONS,
    "DELETE FROM cms_nodes WHERE id = ?",
    expected_params=1,
]()


# ---------------------------------------------------------------------------
# 2. Pyramid `mer_retry` & Turso MVCC `mer_tm` Policies
# ---------------------------------------------------------------------------


struct CmsRetryPolicy(MerRetryPolicy):
    """Retry Turso MVCC write/snapshot conflicts up to 3 attempts (never `CommitOutcomeUnknown`)."""

    comptime Err = NoneType
    comptime ATTEMPTS: Int = 3

    @staticmethod
    def is_retryable(err: MerError[NoneType]) -> Bool:
        return err.is_sql_retryable_conflict()


struct CmsTmPolicy(MerTmPolicy):
    """Per-request Turso MVCC `BEGIN CONCURRENT` transaction manager for unsafe HTTP methods."""

    comptime TX_MODE: SqlTransactionMode = SqlTransactionMode.concurrent

    @staticmethod
    def activate_hook(req: MerRequest) -> Bool:
        return req.method_is_unsafe()

    @staticmethod
    def commit_veto(req: MerRequest, resp: MerResponse) -> Bool:
        return resp.status_code >= UInt16(400) or req.dbsession_is_doomed()


# ---------------------------------------------------------------------------
# 3. Domain Records & Typed JSON Serializers (`MerJsonWritable`)
# ---------------------------------------------------------------------------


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


# ---------------------------------------------------------------------------
# 4. Node Hierarchy Validation & Lookup Helpers
# ---------------------------------------------------------------------------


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


# ---------------------------------------------------------------------------
# 5. Effect Error Bridges & Construction Helpers
# ---------------------------------------------------------------------------


def cms_on_sql_mem(err: MemoryError) -> SqlError:
    return SqlError.from_memory(err)


def cms_on_identity_mem(err: MemoryError) -> IdentityError:
    return IdentityError.from_memory(err)


def sql_err_to_mer(cap: NoneType, var err: SqlError) -> MerError[NoneType]:
    _ = cap
    return MerError[NoneType].from_sql(err)


def identity_err_to_mer(
    cap: NoneType, var err: IdentityError
) -> MerError[NoneType]:
    _ = cap
    return MerError[NoneType].from_identity(err)


def cms_sql_construction[
    R: HasMemory & Deinitable = CmsEnv
](
    mem: PreparedMemory,
) raises MemoryError -> EffectConstruction[SqlError, R]:
    return EffectConstruction[SqlError, R](mem.try_clone(), cms_on_sql_mem)


def cms_identity_construction[
    R: HasMemory & Deinitable = CmsEnv
](
    mem: PreparedMemory,
) raises MemoryError -> EffectConstruction[IdentityError, R]:
    return EffectConstruction[IdentityError, R](
        mem.try_clone(), cms_on_identity_mem
    )


def lift_sql_effect[
    A: Movable & Deinitable, R: HasMemory & Deinitable = CmsEnv
](
    var eff: Effect[A, SqlError, R],
    mer_c: EffectConstruction[MerError[NoneType], R],
) -> Effect[A, MerError[NoneType], R]:
    return eff^.map_error_with_storage[
        NoneType, MerError[NoneType], sql_err_to_mer
    ](mer_c, NoneType())


def lift_identity_effect[
    A: Movable & Deinitable, R: HasMemory & Deinitable = CmsEnv
](
    var eff: Effect[A, IdentityError, R],
    mer_c: EffectConstruction[MerError[NoneType], R],
) -> Effect[A, MerError[NoneType], R]:
    return eff^.map_error_with_storage[
        NoneType, MerError[NoneType], identity_err_to_mer
    ](mer_c, NoneType())


# ---------------------------------------------------------------------------
# 6. Runtime Migration Steps, Verification Queries & Idempotent Seed / RBAC Bootstrap
# ---------------------------------------------------------------------------


def build_cms_migration_steps() raises -> List[MigrationStep]:
    """Compose untouched `identity_migration_step()` (`202610090001`) with reversible
    `CMS_MIGRATIONS` (`202610090002..202610090003`) in ONE unified `_sqlx_migrations` journal.
    """
    var id_mig = identity_migration_step()
    var cms_steps = CMS_MIGRATIONS.to_migration_steps()
    if len(cms_steps) > 0 and cms_steps[0].version <= id_mig.version:
        raise Error(
            "CMS_MIGRATIONS first version must strictly exceed"
            " identity_migration_step().version"
        )
    var steps = List[MigrationStep](capacity=1 + len(cms_steps))
    steps.append(id_mig^)
    while len(cms_steps) > 0:
        steps.append(cms_steps.pop(0))
    return steps^


def build_cms_verification_queries() -> List[SqlVerificationQuery]:
    """Build runtime Turso `describe()` query list for `migrate verify` CLI subcommand."""
    var queries = List[SqlVerificationQuery](capacity=6)
    queries.append(
        SqlVerificationQuery(
            String("list_all_nodes"),
            CMS_Q_ALL_NODES.sql_string(),
            Int64(CMS_Q_ALL_NODES.PARAM_COUNT),
        )
    )
    queries.append(
        SqlVerificationQuery(
            String("revisions_for_node"),
            CMS_Q_REVISIONS_FOR_NODE.sql_string(),
            Int64(CMS_Q_REVISIONS_FOR_NODE.PARAM_COUNT),
        )
    )
    queries.append(
        SqlVerificationQuery(
            String("revision_by_num"),
            CMS_Q_REVISION_BY_NUM.sql_string(),
            Int64(CMS_Q_REVISION_BY_NUM.PARAM_COUNT),
        )
    )
    queries.append(
        SqlVerificationQuery(
            String("count_nodes"),
            String(CMS_Q_COUNT_NODES.SQL),
            Int64(CMS_Q_COUNT_NODES.param_count),
        )
    )
    queries.append(
        SqlVerificationQuery(
            String("recent_revisions"),
            String(CMS_Q_RECENT_REVS.SQL),
            Int64(CMS_Q_RECENT_REVS.param_count),
        )
    )
    queries.append(
        SqlVerificationQuery(
            String("search_nodes"),
            String(CMS_Q_SEARCH_NODES.SQL),
            Int64(CMS_Q_SEARCH_NODES.param_count),
        )
    )
    return queries^


def build_cms_bootstrap_plan() -> BootstrapPlan:
    """Build idempotent RBAC seed plan executed via single-use linear `IdentityBootstrapHandle`."""
    var plan = BootstrapPlan()
    plan.add_role(String("viewer"))
    plan.add_role(String("editor"))
    plan.add_role(String("admin"))

    plan.add_role_permission(String("viewer"), String("view"))
    plan.add_role_permission(String("editor"), String("view"))
    plan.add_role_permission(String("editor"), String("edit"))
    plan.add_role_permission(String("admin"), String("view"))
    plan.add_role_permission(String("admin"), String("edit"))
    plan.add_role_permission(String("admin"), String("delete"))

    plan.add_account(
        String(CMS_DEMO_VIEWER_USER),
        String(CMS_DEMO_VIEWER_PASS),
        String("viewer"),
    )
    plan.add_account(
        String(CMS_DEMO_EDITOR_USER),
        String(CMS_DEMO_EDITOR_PASS),
        String("editor"),
    )
    plan.add_account(
        String(CMS_DEMO_ADMIN_USER),
        String(CMS_DEMO_ADMIN_PASS),
        String("admin,editor"),
    )
    return plan^


def _push_rev_insert(
    mut batch: SqlBatch,
    node_id: Int64,
    rev_num: Int64,
    title: String,
    body_md: String,
    author: String,
    note: String,
) raises SqlError:
    batch.push(
        CMS_Q_INSERT_REV.bind(
            node_id, rev_num, title, body_md, author, note
        )
    )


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
    var parent_opt = Optional[Int64](None) if parent_id == Int64(
        0
    ) else Optional[Int64](parent_id)
    batch.push(
        CMS_Q_INSERT_SEED_NODE.bind(
            node_id,
            parent_opt,
            slug,
            kind,
            title,
            summary,
            body_md,
            acl_preset,
            author,
        )
    )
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
            "# Documentation\n\nBrowse technical guides persisted in **Turso"
            " MVCC** inside a bounded `Region[MerSqlSeg]` partition."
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
            " negotiation, and Data Protection identity sessions."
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
            " hierarchical Turso MVCC wiki built on `@mpkgs/mer`.\n\n## Key"
            " Capabilities\n\n- Nested folders and pages traversed dynamically"
            " from `cms_nodes`\n- MultiView negotiation for `text/html`,"
            " `text/markdown`, and `application/json`\n- Immutable revision"
            " history with one-click restore in `cms_revisions` under `mer_tm`"
            " `BEGIN CONCURRENT` + `mer_retry`\n- Data Protection keyring"
            " identity cookies with `ProtectedRequestGrant` CSRF"
            " protection\n\n```bash\nzig build &&"
            " ./zig-out/bin/mer_traversal_cms serve --db-path wiki.db\n```"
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
            "How 8 disjoint regional segments power zero-leak HTTP + Turso MVCC"
            " + Identity + Web Security."
        ),
        (
            "# Architecture & Memory Model\n\nEvery request runs inside a fixed"
            " consumer budget split across **8 disjoint segments**:\n\n- 5 core"
            " ASGI/Effect segments\n- `MerSqlSeg` for bounded Turso MVCC"
            " queries and `BEGIN CONCURRENT` transactions\n- `MerIdentitySeg`"
            " for hardened `identity_rs` authentication, RBAC role claims, and"
            " antiforgery\n- `MerWebSeg` for per-request CSP nonces and browser"
            " security headers\n\n> Zero global-heap escapes and"
            " `active_bytes=0` verified on clean shutdown."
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
            " cookie: `.MerCms.Auth` (Data Protection AES-256-CBC + HMAC-SHA256,"
            " `HttpOnly`, `SameSite=Lax`)\n- CSRF policy: `identity_rs`"
            " `ProtectedRequestGrant` antiforgery verified against trusted"
            " origins\n- Static assets: Pure-Mojo `EmbeddedViteAssets` `.rodata`"
            " bundle served zero-copy at `/static/`"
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


def _fail_unit_in_env[
    R: HasMemory & Deinitable
](mut env: R, var err: MerError[NoneType]) -> Effect[
    NoneType, MerError[NoneType], R
]:
    var mc: EffectConstruction[MerError[NoneType], R]
    try:
        mc = EffectConstruction[MerError[NoneType], R](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
    except mem_err:
        _ = err^
        return Effect[NoneType, MerError[NoneType], R].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    return Effect[
        NoneType, MerError[NoneType], R
    ].from_result_once_with_storage(
        mc, Outcome[NoneType, MerError[NoneType]].failure(err^)
    )


def _fail_unit(
    mut env: CmsEnv, var err: MerError[NoneType]
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    return _fail_unit_in_env[CmsEnv](env, err^)


def _run_identity_bootstrap_in_env[
    R: HasIdentity
    & HasIdentityMemory
    & HasSqlClient
    & HasSqlMemory
    & HasSqlTokioRuntime
    & Deinitable
](
    var cap: NoneType, var unused: NoneType, mut env: R
) -> Effect[NoneType, MerError[NoneType], R]:
    _ = cap
    _ = unused
    var mer_c: EffectConstruction[MerError[NoneType], R]
    var id_c: EffectConstruction[IdentityError, R]
    try:
        mer_c = EffectConstruction[MerError[NoneType], R](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        id_c = cms_identity_construction[R](env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], R].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var boot: IdentityBootstrapHandle
    try:
        boot = env.identity().take_bootstrap_handle()
    except id_err:
        env.identity().seal_bootstrap()
        return _fail_unit_in_env[R](
            env, MerError[NoneType].from_identity(id_err)
        )
    var plan = build_cms_bootstrap_plan()
    var apply_eff = env.identity().apply_bootstrap[R](id_c, boot^, plan)
    env.identity().seal_bootstrap()
    return lift_identity_effect[NoneType, R](apply_eff^, mer_c)


def _after_seed_count_in_env[
    R: HasIdentity
    & HasIdentityMemory
    & HasSqlClient
    & HasSqlMemory
    & HasSqlTokioRuntime
    & Deinitable
](
    var cap: NoneType, var count: Int64, mut env: R
) -> Effect[NoneType, MerError[NoneType], R]:
    _ = cap
    var mer_c: EffectConstruction[MerError[NoneType], R]
    var sql_c: EffectConstruction[SqlError, R]
    try:
        mer_c = EffectConstruction[MerError[NoneType], R](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction[R](env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], R].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    if count > Int64(0):
        return _run_identity_bootstrap_in_env[R](NoneType(), NoneType(), env)
    var batch: SqlBatch
    try:
        batch = build_starter_seed_batch()
    except sql_err:
        return _fail_unit_in_env[R](env, sql_err_to_mer(NoneType(), sql_err))
    return (
        lift_sql_effect[UInt64, R](
            env.sql_client().batch[R](sql_c, batch^), mer_c
        )
        .map_with_storage[NoneType, NoneType, _drop_u64_to_unit](
            mer_c, NoneType()
        )
        .flat_map_once_with_storage[
            NoneType, NoneType, _run_identity_bootstrap_in_env[R]
        ](mer_c, NoneType())
    )


def cms_seed_only_in_env[
    R: HasIdentity
    & HasIdentityMemory
    & HasSqlClient
    & HasSqlMemory
    & HasSqlTokioRuntime
    & Deinitable
](mut env: R) -> Effect[NoneType, MerError[NoneType], R]:
    """Idempotently seed starter CMS nodes/revisions and identity RBAC roles/accounts."""
    var mer_c: EffectConstruction[MerError[NoneType], R]
    var sql_c: EffectConstruction[SqlError, R]
    try:
        mer_c = EffectConstruction[MerError[NoneType], R](
            env.memory().try_clone(), mer_on_memory_error[NoneType]
        )
        sql_c = cms_sql_construction[R](env.memory())
    except mem_err:
        return Effect[NoneType, MerError[NoneType], R].refused(
            mem_err^, mer_on_memory_error[NoneType]
        )
    var stmt = CMS_Q_COUNT_NODES.bind()
    return lift_sql_effect[Int64, R](
        env.sql_client().scalar_i64[R](sql_c, stmt^), mer_c
    ).flat_map_once_with_storage[
        NoneType, NoneType, _after_seed_count_in_env[R]
    ](mer_c, NoneType())


def cms_seed_only_effect(
    mut env: CmsEnv,
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    """Idempotently seed starter CMS nodes/revisions and identity RBAC roles/accounts."""
    return cms_seed_only_in_env[CmsEnv](env)


def _after_migrate_up(
    var cap: _AfterMigrateCap, var applied: UInt64, mut env: CmsEnv
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    _ = applied
    _ = cap^
    return cms_seed_only_effect(env)


def cms_startup_seed_effect(
    mut env: CmsEnv,
) -> Effect[NoneType, MerError[NoneType], CmsEnv]:
    """Run unified `_sqlx_migrations` (identity + CMS), seed starter wiki, and seal RBAC bootstrap."""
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
    var steps: List[MigrationStep]
    try:
        steps = build_cms_migration_steps()
    except err:
        return _fail_unit(
            env,
            MerError[NoneType].config(
                String("CMS migration step error: ") + String(err)
            ),
        )
    var migrator: SqlMigrator
    try:
        migrator = SqlMigrator.create(
            env.sql_client(), CMS_MIGRATION_JOURNAL, steps
        )
    except sql_err:
        return _fail_unit(env, sql_err_to_mer(NoneType(), sql_err))
    var mig_eff = lift_sql_effect(migrator.migrate_up(sql_c), mer_c)
    return mig_eff^.flat_map_once_with_storage[
        _AfterMigrateCap, NoneType, _after_migrate_up
    ](mer_c, _AfterMigrateCap(migrator^))


# ---------------------------------------------------------------------------
# 7. Compile-Time Verified Statement Builders & Row Decoders
# ---------------------------------------------------------------------------


def stmt_list_all_nodes() -> OneShotStatement:
    return CMS_Q_ALL_NODES.bind()


def stmt_revisions_for_node(node_id: Int64) -> OneShotStatement:
    return CMS_Q_REVISIONS_FOR_NODE.bind(node_id)


def stmt_revision_by_num(node_id: Int64, rev_num: Int64) -> OneShotStatement:
    return CMS_Q_REVISION_BY_NUM.bind(node_id, rev_num)


def stmt_recent_revisions(limit: Int) -> OneShotStatement:
    return CMS_Q_RECENT_REVS.bind(Int64(limit))


def stmt_search_nodes(query: String) -> OneShotStatement:
    var pat = String("%") + query + String("%")
    return CMS_Q_SEARCH_NODES.bind(pat, pat, pat, pat)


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
    var parent_opt = Optional[Int64](None) if parent_id == Int64(
        0
    ) else Optional[Int64](parent_id)
    var pub_i64 = Int64(1) if published else Int64(0)
    batch.push(
        CMS_Q_INSERT_NODE.bind(
            parent_opt,
            slug,
            kind,
            title,
            summary,
            body_md,
            acl_preset,
            pub_i64,
            author,
        )
    )
    if parent_id == Int64(0):
        batch.push(
            CMS_Q_INSERT_REV_ROOT_SLUG.bind(title, body_md, author, note, slug)
        )
    else:
        batch.push(
            CMS_Q_INSERT_REV_CHILD_SLUG.bind(
                title, body_md, author, note, parent_id, slug
            )
        )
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
    var pub_i64 = Int64(1) if published else Int64(0)
    batch.push(
        CMS_Q_UPDATE_NODE.bind(
            title, summary, body_md, acl_preset, pub_i64, next_rev, author, node_id
        )
    )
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
    batch.push(
        CMS_Q_RESTORE_NODE.bind(title, body_md, next_rev, author, node_id)
    )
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
        batch.push(CMS_Q_DELETE_REVS.bind(ids[i]))
    for i in range(len(ids)):
        batch.push(CMS_Q_DELETE_NODE.bind(ids[i]))
    return batch^


def verify_cms_db_comptime():
    """Force compile-time evaluation of all Turso migration & query verification witnesses."""
    comptime assert (
        _CMS_MIGS_VERIFIED.step_count == 2
    ), "CMS_MIGRATIONS must contain 2 ascending reversible CMS migrations (cms_nodes + cms_revisions)"
    comptime assert (
        _CMS_MIGS_VERIFIED.reversibility_verified
    ), "CMS_MIGRATIONS must round-trip up -> down -> up on Turso"
    comptime assert (
        _CMS_Q_ALL_NODES_VERIFIED == 12
    ), "CMS_Q_ALL_NODES must describe 12 columns on Turso"
    comptime assert (
        _CMS_Q_REVISIONS_VERIFIED == 8
    ), "CMS_Q_REVISIONS_FOR_NODE must describe 8 columns on Turso"
    comptime assert (
        _CMS_Q_REV_BY_NUM_VERIFIED == 8
    ), "CMS_Q_REVISION_BY_NUM must describe 8 columns on Turso"
    comptime assert (
        CMS_Q_COUNT_NODES.col_count == 1
    ), "CMS_Q_COUNT_NODES must describe 1 column on Turso"
    comptime assert (
        CMS_Q_RECENT_REVS.col_count == 7
    ), "CMS_Q_RECENT_REVS must describe 7 columns on Turso"
    comptime assert (
        CMS_Q_SEARCH_NODES.col_count == 12
    ), "CMS_Q_SEARCH_NODES must describe 12 columns on Turso"
