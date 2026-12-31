#!/usr/bin/env python3
"""The README and docs/, compared with the extension.

    ONCE_ROOT=DIR ONCE_BIN=PG/bin python tests/docs.py

- docs/settings.md: its tables name every setting and every index option, no other, each with its default and with how it takes effect.
- Every setting, function and view of the extension that a page names exists.
- Every link from one page to another, and to a heading, leads somewhere.
- The configuration and the SQL of README.md, docs/settings.md and docs/operations.md run as they stand, in their order. (docs/switch.md has
  tests/switch.py; docs/hybrid.md and docs/shards.md have X92 and X91 of tests/once.py.)

DOCS_DIR names another folder to read the pages from: a copy with a fault in it, to see that the test finds it."""
import os, re, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE / "tests"))
os.environ["ONCE_REBUILD_WAIT"] = "-1"  # (once.Node writes a value for calipers.rebuild_wait: write its default)
import once
from once import HalfVector, check, cohere

PAGES = Path(os.environ.get("DOCS_DIR", HERE))
RUN = ["README.md", "docs/settings.md", "docs/operations.md"]
N = 20_000
bad = []


def ok(what, good, detail=""):
    print(("ok    " if good else "WRONG ") + what + (f": {detail}" if detail else ""), flush=True)
    if not good:
        bad.append(what)


def pages():
    return {str(p.relative_to(PAGES)): p.read_text() for p in [PAGES / "README.md", *sorted((PAGES / "docs").glob("*.md"))]}


def prose(text):
    """The text without its code blocks."""
    return re.sub(r"^ *```.*?^ *```$", "", text, flags=re.S | re.M)


def anchors(text):
    """The names that GitHub gives a page's headings."""
    seen, out = {}, set()
    for h in re.findall(r"^#+ +(.+?) *$", prose(text), re.M):
        h = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", h)
        a = re.sub(r"[^\w\- ]", "", h.lower()).replace(" ", "-")
        n = seen.get(a, 0)
        seen[a] = n + 1
        out.add(a if n == 0 else f"{a}-{n}")
    return out


def links(text_of):
    wrong, count = [], 0
    for name, text in text_of.items():
        for target in re.findall(r"\]\(([^)\s]+)\)", prose(text)):
            if re.match(r"[a-z]+:", target):
                continue
            count += 1
            path, _, anchor = target.partition("#")
            to = (HERE / name).parent.joinpath(path).resolve() if path else (HERE / name).resolve()
            rel = str(to.relative_to(HERE)) if to.is_relative_to(HERE) else None
            if rel is None or not (rel in text_of or to.exists()):
                wrong.append(f"{name}: {target}: no such file")
            elif anchor and (rel not in text_of or anchor not in anchors(text_of[rel])):
                wrong.append(f"{name}: {target}: no such heading")
    ok(f"{count} links between the pages", count > 50 and not wrong, "; ".join(wrong))


def tables(text, first):
    """The rows of each table whose first column is headed `first`, as dicts."""
    out, head = [], None
    for line in text.splitlines():
        cells = [c.strip() for c in re.split(r"(?<!\\)\|", line.strip())[1:-1]] if line.startswith("|") else None
        if cells is None:
            head = None
        elif head is None:
            head = cells
        elif head[0] == first and not set(line) <= set("|-: "):
            assert len(cells) == len(head), line
            out.append(dict(zip(head, cells)))
    return out


def same(what, page, real):
    """`page` and `real` are {name: (value, ...)}."""
    for name in sorted(page.keys() | real.keys()):
        if name not in page:
            ok(f"{what} {name}", False, f"not in the tables; it is {real[name]}")
        elif name not in real:
            ok(f"{what} {name}", False, "in the tables, but the extension has none of this name")
        elif page[name] != real[name]:
            ok(f"{what} {name}", False, f"the page says {page[name]}, the extension {real[name]}")
    ok(f"{len(real)} {what}s in docs/settings.md", page == real)


def settings(c, text):
    effect = {"user": "session", "superuser": "superuser", "sighup": "reload", "postmaster": "restart"}
    real = {}
    for name, context, source, now, boot in c.execute("SELECT name, context, source, setting, coalesce(boot_val, '') FROM pg_settings WHERE name LIKE 'calipers.%' AND context <> 'internal'").fetchall():
        shown = c.execute("SELECT current_setting(%s)", (name,)).fetchone()[0]
        # (the server's configuration may give a value, but it must be the built-in one: calipers.preload is told by itself)
        assert now == boot, (name, now, boot)
        real[name] = (shown or "''", effect[context], source)
    # A server's own file gives this one's value to the first process that needs it, and the server keeps it until it stops: X67.
    assert real["calipers.cache_dir"][1] == "reload"
    real["calipers.cache_dir"] = (real["calipers.cache_dir"][0], "restart", real["calipers.cache_dir"][2])
    preset = {n: v for n, v in real.items() if v[2] not in ("default", "configuration file")}
    assert not preset, preset
    real = {n: v[:2] for n, v in real.items()}
    rows = [r for r in tables(text, "Setting") if "Takes effect" in r]
    page = {r["Setting"].strip("`"): (r["Default"].strip("`"), r["Takes effect"]) for r in rows}
    assert len(page) == len(rows), "a setting stands in two rows"
    same("setting", page, real)
    # pg_settings does not list every setting. The source does.
    defined = set(re.findall(r'define_\w+_guc\w*\(\s*c"(calipers\.\w+)"', "\n".join(p.read_text() for p in (HERE / "src").glob("*.rs"))))
    assert real.keys() < defined, real.keys() - defined
    left = sorted(n for n in defined if f"`{n}`" not in text)
    ok(f"{len(defined)} settings defined in the source are on the page", not left, ", ".join(left))
    return defined


def options(c, text):
    """No catalog shows an option's default, so the source is what the page is compared with, and the server is asked that each value works."""
    src = (HERE / "src/lib.rs").read_text()
    headroom = re.search(r"NORM_HEADROOM: f64 = ([\d.]+);", (HERE / "src/am.rs").read_text())[1]
    real = {}
    for kind, name, default in re.findall(r'add_(\w+)_reloption\(\s*RELOPT_KIND[^,]*,\s*c"(\w+)"\.as_ptr\(\),\s*c"(?:[^"\\]|\\.)*"\.as_ptr\(\),\s*([^,]+),', src):
        real[name] = ({"am::NORM_HEADROOM": headroom, "std::ptr::null()": "not set"}.get(default, default),)
    assert len(real) == src.count("_reloption(\n"), "an option that this test does not read"
    page = {r["Option"].strip("`"): (r["Default"].strip("`"),) for r in tables(text, "Option")}
    same("index option", page, real)
    c.execute("CREATE TABLE opt (v vector(3))")
    for name, (value,) in real.items():
        if value != "not set":
            c.execute(f"CREATE INDEX ON opt USING calipers (v) WITH ({name} = {value})")
    c.execute("DROP TABLE opt")


def names(c, text_of, defined):
    objects = {r[0] for r in c.execute("SELECT proname FROM pg_proc WHERE proname ~ '^calipers_' UNION SELECT relname FROM pg_class WHERE relname ~ '^calipers_' UNION SELECT 'pg_calipers'").fetchall()}
    wrong = []
    for name, text in text_of.items():
        if name == "docs/storage-once.md":  # (a design note from before the extension had its name)
            continue
        wrong += [f"{name}: {s}" for s in sorted(set(re.findall(r"\bcalipers\.[a-z]\w+", text))) if s not in defined]
        if name in RUN:
            wrong += [f"{name}: {f}" for f in sorted(set(re.findall(r"(?<![\w/])calipers_[a-z]\w+", text))) if f not in objects | {"calipers_migrate"}]
    ok("the settings, functions and views that the pages name exist", not wrong, "; ".join(wrong))


def blocks(text, kind):
    return re.findall(rf"^```{kind}\n(.*?)^```$", text, re.S | re.M)


def statements(sql):
    out, cur = [], ""
    for part in re.findall(r"--[^\n]*|'(?:[^']|'')*'|[^-';]+|-|;", sql):
        if part == ";":
            out.append(cur.strip())
            cur = ""
        elif not part.startswith("--"):
            cur += part
    assert not cur.strip(), cur
    return out


def plan(raw, q, args):
    return "\n".join(r[0] for r in raw.execute("EXPLAIN (COSTS OFF) " + q, args).fetchall())


def run(n, text_of):
    data = cohere(100_000)
    faces = data[:1000, :512] - data[:1000, :512].mean(0)  # (about zero, so that few are within a radius of each other)
    for name in RUN:
        c = n.connect()
        raw = once.psycopg.RawCursor(c)
        count, searches = 0, 0
        if name == "docs/operations.md":  # (its example of a partitioned table)
            c.execute("CREATE TABLE docs (id int, embedding halfvec(768)) PARTITION BY RANGE (id)")
            c.execute("CREATE TABLE docs_1 PARTITION OF docs FOR VALUES FROM (0) TO (1000)")
            c.execute("INSERT INTO docs SELECT id, embedding FROM items WHERE id < 1000")
        for block in blocks(text_of[name], "sql"):
            if "DROP EXTENSION" in block:  # (V14 of tests/once.py takes this step on an old index)
                continue
            for q in statements(block):
                args = None
                if "$1" in q:
                    args = [once.Vector(faces[905])] if "photos" in q else [HalfVector(data[N + 5])]
                try:
                    cur = raw.execute(q, args)
                    rows = cur.fetchall() if cur.description else None
                except once.psycopg.Error as e:
                    ok(f"{name}: {q[:90]}", False, str(e).splitlines()[0])
                    continue
                count += 1
                if q.startswith("CREATE EXTENSION"):
                    once.register_vector(c)
                    raw = once.psycopg.RawCursor(c)
                elif q.startswith("CREATE TABLE items"):
                    with c.cursor().copy("COPY items FROM STDIN WITH (FORMAT BINARY)") as cp:
                        cp.set_types(["int8", "int4", "halfvec"])
                        for i in range(N):
                            cp.write_row((i, i % 20, HalfVector(data[i])))
                elif q.startswith("CREATE TABLE photos"):
                    for i in range(300):
                        c.execute("INSERT INTO photos VALUES (%s, %s::vector[])", (i, [once.Vector(faces[j]) for j in (3 * i, 3 * i + 1, 3 * i + 2)]))
                elif q.startswith("CREATE TABLE people"):
                    c.execute("INSERT INTO people VALUES ('Person A', %s), ('Person B', %s)", (once.Vector(faces[30]), once.Vector(faces[31])))
                    c.execute("VACUUM ANALYZE")
                elif q.startswith("CREATE INDEX items_embedding"):
                    c.execute("VACUUM ANALYZE items")
                elif q.startswith("SELECT id FROM"):
                    searches += 1
                    by_index = plan(raw, q, args)
                    c.execute("SET enable_indexscan = off")
                    c.execute("SET enable_bitmapscan = off")
                    by_table = plan(raw, q, args)
                    want = raw.execute(q, args).fetchall()
                    c.execute("RESET enable_indexscan")
                    c.execute("RESET enable_bitmapscan")
                    # (300 photos are few: the planner may read that table)
                    good = "Seq Scan" in by_table and ("photos" in q or "items_embedding" in by_index) and rows and sorted(rows) == sorted(want)
                    ok(f"{name}: {q[:70]}", bool(good), f"{len(rows)} rows")
                elif "ATTACH PARTITION" in q:
                    valid = c.execute("SELECT indisvalid FROM pg_index WHERE indexrelid = 'docs_v'::regclass").fetchone()[0]
                    ok(f"{name}: the index of the partitioned table is valid", valid)
                elif "calipers_verify(" in q:
                    ok(f"{name}: calipers_verify", len(rows) == 2 and all(r[1] is True for r in rows), str(rows))
                elif "calipers_table_reads" in q:
                    ok(f"{name}: no index reads the table", rows == [], str(rows))
                elif "calipers_measure_recall(" in q:
                    ok(f"{name}: calipers_measure_recall", rows[0][0] == 100 and rows[0][1] > 0.9, str(rows))
                elif "calipers_files()" in q or "calipers_rebuild(" in q or "calipers_calibrate(" in q:
                    ok(f"{name}: {q[:60]}", bool(rows), f"{len(rows)} rows")
        c.close()
        ok(f"{name}: its SQL runs", count > 3, f"{count} statements")
        if name == "README.md":
            ok("README.md: its searches", searches == 4, str(searches))


def a_role(n):
    """What docs/settings.md says of a role that is not a superuser, on a server that does not preload the library."""
    n.conf("shared_preload_libraries = ''")
    n.stop()
    n.start()
    n.sql("REVOKE SET ON PARAMETER calipers.recall FROM app")

    def may(q):
        try:
            n.sql(q, user="app")
            return True
        except once.psycopg.errors.InsufficientPrivilege:
            return False

    own = "ALTER ROLE app SET calipers.recall = 0.97"
    before, load = may(own), may("LOAD 'pg_calipers'")
    n.sql("GRANT SET ON PARAMETER calipers.recall TO app")
    ok("a role sets calipers.recall for itself only once it is allowed to", (before, load, may(own)) == (False, False, True))
    ok("its next connection has the value", n.one("SHOW calipers.recall", user="app") == "0.97")


def main():
    text_of = pages()
    links(text_of)
    n = once.Node("docs", 28991).init(preload=True).start()
    c = n.connect()
    c.execute("CREATE EXTENSION pg_calipers CASCADE")
    c.close()
    c = n.connect()
    defined = settings(c, text_of["docs/settings.md"])
    options(c, text_of["docs/settings.md"])
    names(c, text_of, defined)
    c.execute("DROP EXTENSION pg_calipers")
    c.execute("DROP EXTENSION vector")
    c.execute("CREATE ROLE app LOGIN")
    c.close()
    for name in RUN[1:]:
        for conf in blocks(text_of[name], "ini"):
            n.conf(conf)
            n.stop()
            n.start()
            got = {r[0]: r[1] for r in n.sql("SELECT name, setting FROM pg_settings WHERE name = ANY (ARRAY['shared_preload_libraries', 'calipers.preload', 'max_worker_processes'])")}
            ok(f"{name}: a server starts with its configuration", got == {"shared_preload_libraries": "pg_calipers", "calipers.preload": "on", "max_worker_processes": "18"}, str(got))
    run(n, text_of)
    a_role(n)
    n.destroy()
    print(f"\n{len(bad)} wrong" if bad else "\nthe pages agree with the extension")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
