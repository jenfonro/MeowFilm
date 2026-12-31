"""Assemble platform-isolated dual-database SQLite schemas (data & cache) and enforce structural invariants."""
import argparse
import re
import sqlite3
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCHEMA_ROOT = ROOT / "packages/storage/schema"
GENERATED_ROOT = ROOT / "packages/storage/generated"

SNAKE_CASE_RE = re.compile(r"^[a-z][a-z0-9_]*$")
BARE_TIME_COL_RE = re.compile(r"(?:_at|_until|_time)$")
TIME_POINT_COL_RE = re.compile(r"_(?:at|until)_ms$")

TARGETS = {
    "data-standalone": {
        "role": "data",
        "layers": ("data/core", "data/runtime"),
        "outputs": (GENERATED_ROOT / "schema-data-standalone.sql",),
    },
    "data-windows": {
        "role": "data",
        "layers": ("data/core", "data/runtime", "data/shared", "data/music", "data/windows"),
        "outputs": (GENERATED_ROOT / "schema-data-windows.sql",),
    },
    "data-ios": {
        "role": "data",
        "layers": ("data/core", "data/runtime", "data/shared", "data/music", "data/ios"),
        "outputs": (
            GENERATED_ROOT / "schema-data-ios.sql",
            ROOT / "native/MeowKit/Sources/MeowStorage/Resources/storage-data-schema.sql",
        ),
    },
    "cache-standalone": {
        "role": "cache",
        "layers": ("cache/core", "cache/runtime"),
        "outputs": (GENERATED_ROOT / "schema-cache-standalone.sql",),
    },
    "cache-windows": {
        "role": "cache",
        "layers": ("cache/core", "cache/runtime", "cache/shared", "cache/windows"),
        "outputs": (GENERATED_ROOT / "schema-cache-windows.sql",),
    },
    "cache-ios": {
        "role": "cache",
        "layers": ("cache/core", "cache/runtime", "cache/shared", "cache/ios"),
        "outputs": (
            GENERATED_ROOT / "schema-cache-ios.sql",
            ROOT / "native/MeowKit/Sources/MeowStorage/Resources/storage-cache-schema.sql",
        ),
    },
}


def collect_sql(layers: tuple[str, ...]) -> list[tuple[str, Path, str]]:
    modules: list[tuple[str, Path, str]] = []
    for layer in layers:
        layer_dir = SCHEMA_ROOT / layer
        if not layer_dir.is_dir():
            raise SystemExit(f"missing schema layer directory: {layer_dir.relative_to(ROOT)}")
        files = sorted(layer_dir.glob("*.sql"), key=lambda path: path.name)
        if not files:
            raise SystemExit(f"empty schema layer directory: {layer_dir.relative_to(ROOT)}")
        for path in files:
            modules.append((layer, path, path.read_text(encoding="utf-8").rstrip()))
    return modules


def index_column_lists(conn: sqlite3.Connection, table_name: str) -> list[list[str]]:
    covered: list[list[str]] = []
    pk_cols = [
        (row[5], row[1])
        for row in conn.execute(f'PRAGMA table_info("{table_name}")').fetchall()
        if row[5] > 0
    ]
    if pk_cols:
        pk_cols.sort(key=lambda item: item[0])
        covered.append([col for _, col in pk_cols])
    for idx in conn.execute(f'PRAGMA index_list("{table_name}")').fetchall():
        idx_name = idx[1]
        is_partial = idx[4]
        if is_partial:
            continue
        idx_cols = [
            row[2]
            for row in sorted(
                conn.execute(f'PRAGMA index_info("{idx_name}")').fetchall(),
                key=lambda r: r[0],
            )
            if row[2] is not None
        ]
        if idx_cols:
            covered.append(idx_cols)
    return covered


def validate_value_tree(target_name: str, name: str, ddl: str, col_rows: list[tuple],
                        pk_cols: list[str], foreign_keys: list[tuple]) -> None:
    label = f"[{target_name}] value-tree {name}"
    if not pk_cols or pk_cols[-1] != "node_id":
        raise SystemExit(f"{label}: primary key must end in node_id")
    prefix_cols = pk_cols[:-1]
    self_fks: dict[int, list[tuple]] = {}
    for fk in foreign_keys:
        if fk[2] == name:
            self_fks.setdefault(fk[0], []).append(fk)
    if not any(
        [row[3] for row in sorted(rows, key=lambda row: row[1])] == prefix_cols + ["parent_id"]
        and [row[4] for row in sorted(rows, key=lambda row: row[1])] == pk_cols
        for rows in self_fks.values()
    ):
        raise SystemExit(f"{label}: missing composite parent foreign key")

    # Isolate the actual tree DDL from owner rows: preserve every CHECK and the
    # self-FK, removing only external references so failures identify tree rules.
    reference = r"REFERENCES\s+(\w+)\s*\([^)]*\)(?:\s+ON\s+(?:DELETE|UPDATE)\s+(?:CASCADE|RESTRICT|NO\s+ACTION|SET\s+(?:NULL|DEFAULT)))*"
    tree_ddl = re.sub(
        r",\s*FOREIGN\s+KEY\s*\([^)]*\)\s*" + reference,
        lambda match: match.group(0) if match.group(1) == name else "",
        ddl, flags=re.I,
    )
    tree_ddl = re.sub(
        reference,
        lambda match: match.group(0) if match.group(1) == name else "",
        tree_ddl, flags=re.I,
    )
    probe = sqlite3.connect(":memory:")
    try:
        probe.execute("PRAGMA foreign_keys = ON")
        probe.execute(tree_ddl)
        col_types = {row[1]: row[2].upper() for row in col_rows}
        root = {col: b"tree" if col_types[col] == "BLOB" else
                1 if col_types[col] in ("INTEGER", "REAL") else "tree"
                for col in prefix_cols}
        for col in prefix_cols:
            allowed = re.search(rf"\b{re.escape(col)}\s+IN\s*\(\s*('(?:[^']|'')*'|\d+)", ddl, re.I)
            if allowed:
                root[col] = probe.execute(f"SELECT {allowed.group(1)}").fetchone()[0]
        kind_column = "value_kind" if "kind" in prefix_cols else "kind"
        root.update(node_id=0, parent_id=None, prop_key=None, item_index=None,
                    bool_value=None, int_value=None, real_value=None, text_value=None)
        root[kind_column] = "object"
        prop_key = "key".encode("utf-16le") if col_types["prop_key"] == "BLOB" else "key"
        child = dict(root, node_id=1, parent_id=0, prop_key=prop_key, **{kind_column: "null"})

        def insert(row: dict) -> None:
            columns = ", ".join(f'"{col}"' for col in row)
            placeholders = ", ".join("?" for _ in row)
            probe.execute(f'INSERT INTO "{name}" ({columns}) VALUES ({placeholders})', tuple(row.values()))

        def expect_rejected(description: str, row: dict) -> None:
            probe.execute("SAVEPOINT invalid_node")
            try:
                try:
                    insert(row)
                except sqlite3.IntegrityError:
                    pass
                else:
                    raise SystemExit(f"{label}: accepted {description}")
            finally:
                probe.execute("ROLLBACK TO invalid_node")
                probe.execute("RELEASE invalid_node")

        probe.execute("SAVEPOINT value_tree")
        try:
            for col, value in (("parent_id", 0), ("prop_key", prop_key), ("item_index", 0)):
                expect_rejected(f"root with {col}", dict(root, **{col: value}))
            insert(root)
            for description, changes in (
                ("child without parent", {"parent_id": None}),
                ("negative parent", {"parent_id": -1}),
                ("self parent", {"parent_id": 1}),
                ("missing parent node", {"node_id": 2, "parent_id": 1}),
                ("child without edge key", {"prop_key": None}),
                ("child with both edge keys", {"item_index": 0}),
                ("negative item index", {"prop_key": None, "item_index": -1}),
                ("negative node id", {"node_id": -1}),
            ):
                expect_rejected(description, dict(child, **changes))
            probe.execute("SAVEPOINT forward_parent")
            insert(dict(child, node_id=2))
            expect_rejected("existing forward parent", dict(child, parent_id=2))
            probe.execute("ROLLBACK TO forward_parent")
            probe.execute("RELEASE forward_parent")

            # Text stored as ANY uses UTF-16 BLOBs; number_text remains TEXT.
            values = {"boolean": ("bool_value", 1), "integer": ("int_value", 1),
                      "real": ("real_value", 1.5),
                      "text": ("text_value", b"ok" if col_types["text_value"] in ("BLOB", "ANY") else "ok"),
                      "number_text": ("text_value", "1")}
            for kind in ("null", "object", "array", *values):
                valid = dict(child, **{kind_column: kind})
                if kind in values:
                    col, value = values[kind]
                    valid[col] = value
                    expect_rejected(f"{kind} without {col}", dict(valid, **{col: None}))
                for col, value in (("bool_value", 1), ("int_value", 1), ("real_value", 1.5), ("text_value", "extra")):
                    if kind not in values or values[kind][0] != col:
                        expect_rejected(f"{kind} with {col}", dict(valid, **{col: value}))
                probe.execute("SAVEPOINT valid_child")
                insert(valid)
                probe.execute("ROLLBACK TO valid_child")
                probe.execute("RELEASE valid_child")
            probe.execute("SAVEPOINT array_child")
            insert(dict(child, prop_key=None, item_index=0))
            probe.execute("ROLLBACK TO array_child")
            probe.execute("RELEASE array_child")
            insert(child)
        finally:
            probe.execute("ROLLBACK TO value_tree")
            probe.execute("RELEASE value_tree")
    finally:
        probe.close()


def validate_sql(target_name: str, layers: tuple[str, ...], modules: list[tuple[str, Path, str]]) -> dict[str, int]:
    conn = sqlite3.connect(":memory:")
    try:
        conn.execute("PRAGMA foreign_keys = ON")
        table_layers: dict[str, str] = {}
        layer_order = {layer: index for index, layer in enumerate(layers)}
        for layer, path, sql in modules:
            if re.search(r"(?im)^\s*(?:ALTER|DROP)\b", sql) or re.search(r"(?i)PRAGMA\s+user_version", sql):
                raise SystemExit(f"[{target_name}] schema module contains migration DDL or user_version: {path.relative_to(SCHEMA_ROOT)}")
            before = {row[0] for row in conn.execute("SELECT name FROM sqlite_schema WHERE type = 'table'")}
            conn.executescript(sql)
            after = {row[0] for row in conn.execute("SELECT name FROM sqlite_schema WHERE type = 'table'")}
            for name in after - before:
                table_layers[name] = layer
        fk_errors = conn.execute("PRAGMA foreign_key_check").fetchall()
        if fk_errors:
            raise SystemExit(f"[{target_name}] foreign_key_check failed: {fk_errors}")

        tables = conn.execute(
            "SELECT name, sql FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
        ).fetchall()
        if not tables:
            raise SystemExit(f"[{target_name}] schema produced no tables")

        table_names = {name for name, _ in tables}
        for required in ("storage_identity", "owner_revisions"):
            if required not in table_names:
                raise SystemExit(f"[{target_name}] missing required core table: {required}")

        for name, ddl in tables:
            if not SNAKE_CASE_RE.match(name):
                raise SystemExit(f"[{target_name}] non-snake_case table name: {name}")
            if name.endswith("_extensions"):
                raise SystemExit(f"[{target_name}] extension table is not allowed: {name}")
            table_layer = table_layers[name]
            for platform in ("windows", "ios"):
                if name.startswith(f"{platform}_") != (Path(table_layer).name == platform):
                    raise SystemExit(f"[{target_name}] platform table name does not match schema layer: {name} ({table_layer})")
            if not re.search(r"\bSTRICT\b", ddl or "", re.I):
                raise SystemExit(f"[{target_name}] table is not STRICT: {name}")

            col_rows = conn.execute(f'PRAGMA table_info("{name}")').fetchall()
            if name == "owner_revisions":
                col_names = [row[1] for row in col_rows]
                if col_names != ["owner", "revision"]:
                    raise SystemExit(f"[{target_name}] owner_revisions must have exact columns [owner, revision], got {col_names}")

            for row in col_rows:
                col, col_type = row[1], (row[2] or "").upper()
                if not SNAKE_CASE_RE.match(col):
                    raise SystemExit(f"[{target_name}] non-snake_case column name: {name}.{col}")
                if col in ("shape_mask", "null_mask") or col.endswith("_extensions"):
                    raise SystemExit(f"[{target_name}] mask or extension column is not allowed: {name}.{col}")
                if BARE_TIME_COL_RE.search(col):
                    raise SystemExit(f"[{target_name}] timestamp column must end in _ms: {name}.{col}")
                if TIME_POINT_COL_RE.search(col) and col_type != "INTEGER":
                    raise SystemExit(f"[{target_name}] non-INTEGER timestamp column: {name}.{col} ({col_type})")

            fk_groups: dict[int, tuple[str, list[tuple[int, str]]]] = {}
            foreign_keys = conn.execute(f'PRAGMA foreign_key_list("{name}")').fetchall()
            for fk in foreign_keys:
                fk_id, seq, ref_table, from_col = fk[0], fk[1], fk[2], fk[3]
                if ref_table not in table_names:
                    raise SystemExit(f"[{target_name}] broken foreign key {name} -> {ref_table}")
                if layer_order[table_layers[ref_table]] > layer_order[table_layer]:
                    raise SystemExit(f"[{target_name}] foreign key refers to a higher schema layer: {name} ({table_layer}) -> {ref_table} ({table_layers[ref_table]})")
                if fk_id not in fk_groups:
                    fk_groups[fk_id] = (ref_table, [])
                fk_groups[fk_id][1].append((seq, from_col))

            if fk_groups:
                indexed_lists = index_column_lists(conn, name)
                for fk_id, (ref_table, items) in fk_groups.items():
                    fk_cols = [col for _, col in sorted(items, key=lambda item: item[0])]
                    fk_len = len(fk_cols)
                    fk_set = set(fk_cols)
                    if not any(len(idx) >= fk_len and set(idx[:fk_len]) == fk_set for idx in indexed_lists):
                        raise SystemExit(
                            f"[{target_name}] unindexed foreign key {name}({', '.join(fk_cols)}) -> {ref_table}"
                        )

            pk_cols = [
                col for _, col in sorted(
                    ((r[5], r[1]) for r in col_rows if r[5] > 0),
                    key=lambda item: item[0],
                )
            ]
            if any(row[1] == "node_id" for row in col_rows):
                validate_value_tree(target_name, name, ddl, col_rows, pk_cols, foreign_keys)
            explicit_indexes: list[tuple[str, bool, bool, list[str]]] = []
            for idx in conn.execute(f'PRAGMA index_list("{name}")').fetchall():
                idx_name, is_unique, origin, is_partial = idx[1], bool(idx[2]), idx[3], bool(idx[4])
                if origin != "c":
                    continue
                idx_cols = [
                    r[2]
                    for r in sorted(
                        conn.execute(f'PRAGMA index_info("{idx_name}")').fetchall(),
                        key=lambda r: r[0],
                    )
                    if r[2] is not None
                ]
                explicit_indexes.append((idx_name, is_unique, is_partial, idx_cols))
            candidates: list[tuple[str, bool, list[str]]] = []
            if pk_cols:
                candidates.append(("PRIMARY KEY", True, pk_cols))
            for idx_name, is_unique, is_partial, idx_cols in explicit_indexes:
                if not is_partial:
                    candidates.append((idx_name, is_unique, idx_cols))
            for idx_name, is_unique, is_partial, idx_cols in explicit_indexes:
                if is_partial or not idx_cols:
                    continue
                for other_name, other_unique, other_cols in candidates:
                    if other_name == idx_name or len(other_cols) < len(idx_cols):
                        continue
                    if other_cols[:len(idx_cols)] != idx_cols:
                        continue
                    if is_unique and (not other_unique or len(other_cols) > len(idx_cols)):
                        continue
                    raise SystemExit(
                        f"[{target_name}] redundant explicit index {name}.{idx_name}({', '.join(idx_cols)}) "
                        f"covered by {other_name}({', '.join(other_cols)})"
                    )

        indexes = conn.execute(
            "SELECT count(*) FROM sqlite_schema WHERE type = 'index' AND name NOT LIKE 'sqlite_%'"
        ).fetchone()[0]
        return {"tables": len(tables), "indexes": indexes}
    finally:
        conn.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate or verify dual-database platform-isolated SQLite schemas.")
    parser.add_argument("--check", action="store_true", help="Verify generated outputs match source modules.")
    args = parser.parse_args()

    stray = sorted(SCHEMA_ROOT.glob("*.sql"))
    if stray:
        names = ", ".join(p.name for p in stray)
        raise SystemExit(f"unexpected flat SQL files in packages/storage/schema/: {names}")

    stats = {}
    for target_name, config in TARGETS.items():
        modules = collect_sql(config["layers"])
        sql = "\n\n".join(
            f"-- module: {path.relative_to(SCHEMA_ROOT).as_posix()}\n{text}"
            for _, path, text in modules
        ) + "\n"
        stats[target_name] = validate_sql(target_name, config["layers"], modules)
        stats[target_name]["bytes"] = len(sql.encode("utf-8"))
        for output in config["outputs"]:
            if args.check:
                if not output.is_file() or output.read_text(encoding="utf-8") != sql:
                    raise SystemExit(f"generated storage schema differs: {output.relative_to(ROOT)}")
            else:
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_text(sql, encoding="utf-8", newline="\n")

    summary = ", ".join(
        f"{name}({info['tables']} tables, {info['indexes']} indexes, {info['bytes']}B)"
        for name, info in stats.items()
    )
    print(f"Storage schemas {'verified' if args.check else 'generated'}: {summary}")


if __name__ == "__main__":
    main()
