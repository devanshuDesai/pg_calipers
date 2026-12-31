# Operations

How to run a server with calipers indexes: what to set first, what happens on standbys and in backups, what to watch, and how to upgrade. Each setting is in [settings](settings.md).

An index has two parts. Its *pages* are ordinary Postgres pages, small, written to the WAL, replicated and backed up. Its *cache file* holds what searches read. Each server makes its own cache file, and can always make it again from the
table and the pages. So a lost or damaged cache file costs time, not data.

## Before you go live

1. **Choose the recall.** Set `calipers.recall` for the application's role (as a superuser), reconnect its connection pool, and [check it on your own queries](#check-the-recall). Until you do, each search is exact, and slower.
2. **Leave memory for the cache files.** They are in the operating system's page cache, not in `shared_buffers`. Plan about 800 bytes a row at 768 dimensions. The query below gives the size.
3. **Leave disk.** Under steady writes, three times the cache files: after a fold the old file stays for an hour, and the next one is written beside it. An automatic rebuild also needs a temporary file of all vectors: 2 bytes a dimension a row for `halfvec`, 4 for `vector`.
   At 10 million rows of `halfvec(768)`, that is 15 GB beside cache files of about 8 GB each. Without the room, the rebuild does not start, and the server's log says so.
4. **Build the index after the first load.** An index created on an empty table works, but is built again as the table grows. On a table in use, write `CREATE INDEX CONCURRENTLY`: an ordinary `CREATE INDEX` stops writes until it ends.
5. **On each server of a group with standbys**, preload the extension and restart:

```ini
shared_preload_libraries = 'pg_calipers'  # add it to the names that are there
calipers.preload = on
max_worker_processes = 18                 # Postgres's default is 8: add 10 to what you have
```

   **Restart the standbys first, then the primary.** A standby must have at least the `max_worker_processes` of its primary. If it has less, Postgres stops its replay, or does not start it.

6. **If the index is by inner product,** set the option `norm_headroom` before the build. A row more than 1.1 times as long as the longest row at the build is refused, so its `INSERT` or `UPDATE` fails, and a logical replication subscriber stops at it. A `REINDEX` by hand sets the limit again from the rows then in the table, so it can also lower it.
7. **If you use `SERIALIZABLE`,** set `max_pred_locks_per_transaction = 1024`. An exact search without an `=` or `IN` filter on a column of the index still locks the whole index, so more transactions must be tried again. `calipers.recall` below 1 avoids this, but a search can then miss rows: [why](internals.md#serializable).
8. **Watch it.** Add the queries of [Monitoring](#monitoring) to your alerts.
9. **Pool connections.** Each connection keeps its own map of each cache file that it searched, and some memory for filters.

## Standbys

A standby gets the index's pages by replication, and makes its cache file itself. This happens in two cases:

- **After new rows, or a `VACUUM`,** on the primary. The standby brings its older file up to date from the index's pages. Searches go on meanwhile, with right rows.
- **After a new build** (`CREATE INDEX`, `REINDEX`, or an automatic rebuild) on the primary. The standby makes the file from its copy of the table: 11 to 13 seconds for 1 million rows, about 3 minutes for 10 million, longer under load. Until then a
  few of its searches read the table, and the others wait. **A search whose `statement_timeout` is shorter than that ends with an error.**

What to do about the second case, from the least to the most:

1. Set `calipers.preload = on`. The standby then starts at once, not at the first query.
2. Leave `calipers.rebuild_wait` at its default, `-1`. At `0` every search reads the table and takes the CPU from the work: in a test with 500,000 rows and 100 queries a second, the file then took 104 seconds, not 8.
3. Choose the hour of rebuilds yourself: set `calipers.reindex_growth = 0` and run `REINDEX INDEX CONCURRENTLY` when it is quiet. Also run it after each large load into an empty table or partition: until then, each search can read the whole table. `calipers_table_reads` lists such an index.
4. Build the index `WITH (codes_in_pages = true)`. The standby is then ready almost at once. The index takes twice the disk, and a build writes WAL as large as the cache file.

Settings do not reach a standby by replication. Set them there too, `calipers.recall` in `postgresql.conf` included. (`ALTER ROLE` and `ALTER DATABASE` do reach it.)

A long query on a standby can be cancelled by replay, as with any index: `hot_standby_feedback` and `max_standby_streaming_delay` work as usual.

## Backups

- **`pg_basebackup`, and tools that copy the data directory,** take the cache files too. A restored server uses them, and brings them up to date after the WAL is replayed.
- **To make backups smaller,** set `calipers.cache_in_backups = off`. A restored server then makes each cache file from the table before its searches are fast.
- **If a backup takes more than an hour,** raise `calipers.replaced_cache_keep` above its length. If not, the backup can miss a cache file, and the restored server makes it again. If an index gets two folds during the backup, it can miss the file all the same.
- **`pg_dump`** keeps the index's definition and options, not its contents: the restore builds it.
- **`pg_upgrade`** does not copy cache files. Each index makes its file again from the table. Do this before you let traffic in: see `calipers_rebuild` in [Functions](#functions).
- **With `calipers.cache_dir` outside the data directory,** backups do not hold the cache files.

After a restore, a `calipers_rebuild` for each index brings it to full speed:

```sql
SELECT i.indexrelid::regclass, calipers_rebuild(i.indexrelid)
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
WHERE a.amname = 'calipers' AND i.indisvalid AND c.relkind = 'i';
```

## Disk and memory

`pg_total_relation_size` counts only the index's pages. This query gives the size of its files (for a superuser, or a member of `pg_monitor`):

```sql
SELECT index::regclass, pg_size_pretty(sum(bytes)) FROM calipers_files() GROUP BY 1;
```

- **When the disk is full,** an insert goes on, and the new rows stay outside the cache file. Searches become slower as those rows grow. The server's log says that the room is missing. A `VACUUM` that must write a whole file fails with `disk_full`: until there is room, `VACUUM (INDEX_CLEANUP OFF)` cleans the table without its indexes.
- **When the cache does not fit in memory,** searches read from the disk. Build the index with `sketch_dims = 384` for shorter slowest searches. `SELECT calipers_prewarm('items_embedding')` reads a file into memory, after a restart of the machine, say.
- **When a build needs memory,** it takes about 0.5 kB a row, 400 MB, and 64 MB for each thread after the first. It also writes a temporary file of all vectors (`temp_file_limit` applies). If the system limits memory strictly (`vm.overcommit_memory = 2`, or an address-space limit), it uses fewer threads or stops with `out of memory`.
- **When memory runs out,** most allocations of the extension end in an error of one session, but not all: a small one that fails can restart the server, as with any extension in Rust or C++. [Details](internals.md#not-yet). In a container, count the cache files in the memory limit:
  they are page cache, which the system can drop, but searches then read from the disk.
- **An idle connection can keep a removed file on the disk** until its next search, or its end. `calipers_files()` lists such files as `removed, still mapped`. Set an idle timeout in your pool.

## What happens by itself

| When | What the extension does | What you see |
|---|---|---|
| New rows pass 10,000 and a sixteenth of the index | A worker writes a new cache file with them (a *fold*) | A `calipers fold` process |
| `VACUUM` removes rows | It marks them in the index, and writes a small mask or a new file | A longer `VACUUM` |
| The index has 4 times the rows of its last build, or its rows have changed much | A worker runs `REINDEX CONCURRENTLY`, one index at a time on a server | A row in `calipers_reindexes` |
| A cache file is missing or damaged | A worker makes it again from the table | A row in `calipers_rebuilds`; searches read the table or wait |

An automatic `REINDEX` stops if another session waits for its lock, and tries again later. It uses CPU and disk without a cost limit. `calipers.reindex_growth = 0` turns it off, with the cost that [Standbys](#standbys) tells.

`REINDEX` by hand is right when your data has changed a lot, when you change an option of the index, and when no trace of deleted rows may stay in it.

## Monitoring

```sql
-- Indexes whose searches read the table in the last 5 minutes. This should give no rows.
SELECT index, reason, since FROM calipers_table_reads WHERE last > now() - interval '5 minutes';

-- Cache files that are being made, and automatic REINDEXes. Rows that stay here for long, or that say 'failed', need a look.
SELECT index, state, phase, rows_done, rows_total, failures FROM calipers_rebuilds WHERE state <> 'done';
SELECT index, state, next_try FROM calipers_reindexes;
```

Run them in each database, and on each server, standbys too: each answer is about the database and the server that you ask. Members of `pg_monitor` can read them. On Postgres 18, `EXPLAIN ANALYZE` shows for each scan how many lists it read, and whether the answer was exact.

### Check the recall

This searches a sample of your queries at a target, and exactly, and compares. It changes nothing. Use 100 queries or more, of the type of the column:

```sql
SELECT measured, recall, recall_low, worst, target_ms, exact_ms
FROM calipers_measure_recall('items_embedding', 0.98, (SELECT array_agg(embedding) FROM (SELECT embedding FROM items LIMIT 100) s));
```

Here the queries are rows of the table, so that you can run it at once. Real searches give a truer answer: keep a few hundred of them in a table. `recall` is the share found, and `recall_low` is that share with a margin for the size of the sample. Alert when `recall_low` falls below
your goal. A fourth argument gives the `LIMIT` of your queries (10 if you leave it out).

If the target is missed, either raise it, or let the extension measure its table on your queries:

```sql
CREATE TABLE sample_queries AS SELECT embedding FROM items LIMIT 200;  -- put your real queries here
SELECT * FROM calipers_calibrate('items_embedding', ARRAY(SELECT embedding FROM sample_queries));

-- and after each automatic rebuild:
ALTER INDEX items_embedding SET (calibrate_with = 'SELECT embedding FROM public.sample_queries');
```

Only the table's owner can calibrate. For `calipers_recalibrate` that means the owner itself: a superuser runs `SET ROLE` first. After a `REINDEX` of your own, call `calipers_recalibrate('items_embedding')`.

### Check an index for damage

```sql
SELECT * FROM calipers_verify('items_embedding');
```

It reads the whole cache file, and compares 100 searches with scans of the table. Both rows should say `ok = true`. The scans take long on a large table (5 seconds in all on 100,000 rows, and more as the table grows): `calipers_verify('items_embedding', 10)` makes 10. Run it after you upgrade pgvector, after a tool rewrote the table (pg_repack, say), and once in a while on a server without `calipers.preload`. With
`calipers.preload`, the server reads each file once a day by itself. A search also checks what it reads, unless the index was built with `read_checks = false`. If any of them finds damage, the server makes the file again, and searches use the table until then.

## Functions

| Call | What it does | Who can |
|---|---|---|
| `calipers_measure_recall(index, target, queries, k)` | Compares searches at a target with exact ones. | who can read the table |
| `calipers_calibrate(index, queries, k)` | Measures the recall table on your queries. | the table's owner |
| `calipers_recalibrate(index)` | The same, with the queries of the option `calibrate_with`. | the table's owner itself |
| `calipers_verify(index, queries)` | Checks the cache file, and 100 exact answers, or as many as you ask for. | who can read the table |
| `calipers_rebuild(index)` | Makes the cache file if it is missing, and waits for it. | who can read the table |
| `calipers_fold(index)` | Moves new rows into the cache file now. | who has the `MAINTAIN` right on the table, as its owner has |
| `calipers_prewarm(index)` | Reads the cache file into memory. | who can read the table |
| `calipers_files()` | Lists the files of this database's indexes. | `pg_monitor` |
| `calipers_index_info(index)` | Shows the index's format, its rows at the last build, and its cache file. | who can read the table |
| `calipers_recall(index)`, `calipers_filtered_recall(index)`, `calipers_calibration(index)` | Show the measured recall for each number of lists. | who can read the table |

A few of them refuse a caller who is not the table's owner if the index has an expression or a predicate, or the table has row-level security. [Why](internals.md#roles-that-are-not-superusers).

On a **partitioned table**, call them for the index of each partition, not for the table's: that one holds no rows, and most of them stop with an error. `CREATE INDEX CONCURRENTLY` does not work on a partitioned table either (a rule of Postgres). Build
each partition's index, then join them:

```sql
CREATE INDEX docs_v ON ONLY docs USING calipers (embedding halfvec_cosine_ops);   -- the table's: holds no rows, not valid yet
CREATE INDEX CONCURRENTLY docs_1_v ON docs_1 USING calipers (embedding halfvec_cosine_ops);   -- for each partition
ALTER INDEX docs_v ATTACH PARTITION docs_1_v;   -- for each partition; after the last one, docs_v is valid
```

To replace a pgvector index of a partitioned table, [`tools/calipers_migrate.py`](../tools/calipers_migrate.py) does these steps for you.

## Security

- Only a superuser can create the extension. Install it, and pgvector, in a schema where only trusted roles can create objects.
- **Encryption inside Postgres does not cover the cache files** (Percona's pg_tde, EDB's TDE). Encrypt the file system, or point `calipers.cache_dir` at an encrypted one.
- **Deleted rows leave traces** in the files until later folds and rebuilds. For strict rules on deletion, see `calipers.erase_removed` in [settings](settings.md#cache-files), and [what it does not remove](internals.md#data-at-rest-and-what-a-delete-leaves).
- Row-level security works, and policies on a filter column of the index are fast. [Details](internals.md#row-level-security).

## When something is wrong

| You see | Likely cause | Do this |
|---|---|---|
| Searches take tens of milliseconds, not one or two | `calipers.recall` is at `1` | Set it. `SHOW calipers.recall` in the application's session. |
| `EXPLAIN` shows a sequential scan | The server is making the cache file, or the query's operator is not that of the index, or it sorts by `1 - distance` | Look at `calipers_table_reads`. Compare the operator with the index's class. |
| A search with a filter is slow, and `EXPLAIN` shows the condition as `Filter`, not `Index Cond` | The column is not in the index | Add it after the vector, and build the index again. For a JSONB expression, also `CREATE STATISTICS`: [why](internals.md#not-yet). |
| The same, and the column is in the index | The index does not answer this condition: `OR` between columns, `IS NULL`, `NOT IN`, `<>` or a range on `text` or `uuid`, or a `timestamp` column against `now()` | Write it in another way: [what each type can answer](internals.md#filter-columns). |
| Slow at times, on a standby only | A new build came from the primary | [Standbys](#standbys) |
| Fewer rows than the `LIMIT` | Fewer rows pass the filter, or the others have a NULL or (under cosine) zero vector | Those rows are not in the index. |
| An insert is refused: the vector is too long | Inner product, and a vector longer than the index admits | Raise `norm_headroom` and `REINDEX`. |
| `DROP DATABASE` waits, then fails | A worker is connected to it | Try again, or `DROP DATABASE ... WITH (FORCE)`. |
| Searches and inserts stop with an error that says to `REINDEX` | Another version of the extension made the index, in an older format | `REINDEX` it: [Upgrading](#upgrading). |

## Upgrading

**From 0.5.0 or earlier, go to [its own steps](#from-050-or-earlier).** The steps here are for 0.6.0 and later: these versions have the same index format.

**With standbys or connection pools, the order matters.** Install the package on every server. Restart the standbys, then the primary. Reconnect the pools. Only then run `ALTER EXTENSION`, on the primary: replication takes it to the standbys. A server or a session
that still runs the older library stops some queries with `could not find function`, once the catalog is the newer one.

Replace the library first. Then have the server run it, and then update the catalog in each database:

1. **If `shared_preload_libraries` has `pg_calipers`, restart the server.** It loaded the library when it started, and every session, a new one too, goes on
   with that one until the restart. `ALTER EXTENSION` does not change this: the catalog can show the new version while the old code runs.
   If it is not there, sessions take the new library when they connect again.
2. Run `ALTER EXTENSION pg_calipers UPDATE`.

`SHOW calipers.version` tells which library a session runs, once it has loaded it (`LOAD 'pg_calipers'`). A library from before 0.6.0 does not have this setting.
`tools/calipers_migrate.py` compares it with the catalog's version and stops if the library is the older one.

### From 0.6.0 to 0.6.1

The index format is the same, so the indexes stay as they are. Install the package, restart the servers that preload it, and run `ALTER EXTENSION pg_calipers UPDATE`.

0.6.1 corrects a fault of the planner's prices in 0.6.0 and earlier: for a search under a narrow filter (a small tenant, a few ids, a join), Postgres could choose a bitmap of
every page of the table. The rows were right, but the search read the whole table. On 100,000 rows such searches took 12 to 829 ms, and now take 0.2 to 0.6 ms. One case is left, see [Not yet](internals.md#not-yet).
A `==>` query that keeps nearly all rows now reads the table, which can be slower than the index: 660 ms against 60 to 190 ms on the same rows.

It also corrects an approximate search of an array column (sets, MaxSim) with `calipers.probes` or `calipers.recall`, when the table holds deleted rows not yet vacuumed and
the search wants about as many rows as the table has. It repeated the search up to 1,166 times: 7 to 10 s in our test of 2,000 rows, now 20 searches and 0.1 s.

A search by cosine with a zero query vector now gives rows, with NaN for their distance, as pgvector's indexes do. Before, it gave none.

A fold (the step that takes new rows into the cache) that is cancelled, or passes `statement_timeout`, while the last of its file goes to the disk now stops there and leaves
no file. Before, it went on to its end, made the new cache live, and then gave the error. The rows were right in both cases.

### From 0.5.0 or earlier

0.6.0 marks its index pages and cache files with new names, and there is no update script from an earlier version. The table's rows and pgvector's columns stay as they
are. **Drop the extension before you install the new package.** In the other order, each search by distance and each insert stops with an error from the moment that a server
runs the new library until you drop the extension.

1. Note the definitions of the indexes (`pg_indexes`). Then, in each database of the primary, with the old library still running:

   ```sql
   DROP EXTENSION pg_calipers CASCADE;   -- drops its indexes too, and all else that uses its types and functions
   ```

2. Install the package on every server. Restart those that preload it, the standbys first, and reconnect the connection pools.
3. In each database of the primary, make the extension and the indexes again:

   ```sql
   CREATE EXTENSION pg_calipers;
   CREATE INDEX docs_embedding ON docs USING calipers (embedding halfvec_cosine_ops, tenant);
   ```

Until an index is built again, searches read the table: the same exact rows, more slowly. An index of 0.5.0 that is left as it was gives no wrong rows: each search
of its table by distance, and each insert into it, stops with an ERROR that says to `REINDEX` it, and `REINDEX` makes it sound. Other reads of the table work. `tests/once.py` V14 does both. From 0.4.0 or earlier, when the extension was named
pg_proven, do the same with `DROP EXTENSION pg_proven CASCADE`, and write `calipers` for `proven` in the settings (`shared_preload_libraries` too, before the restart), the functions and `USING`. When no server runs the old library any more, look for a directory `pg_proven` in the data directory
of each server. It can still hold old cache files, which nothing uses: delete it.

### Going back to an earlier build

Between two builds of one format, an index is read both ways, and a rollback needs no step for the indexes. (For the functions, see the end of this section: after a rollback from 0.6.1 to 0.6.0, `==>` queries stop.) (`cache_layout` in `calipers_index_info`
tells an index's layout, CALIPR08 to CALIPR10.) To go back from 0.6.0 to 0.5.0, take the steps of [From 0.5.0 or earlier](#from-050-or-earlier) with the older package.

A build that does not know an index's format stops each search by distance of its table with an ERROR, and each insert into its table. The server does not crash and gives no
wrong rows. A release before 1.0 may change the format again; its notes will say so.

A library does not change the catalog. The SQL functions of an install are those of the version it was created or updated to. So each
release that adds SQL objects gets a new version and an update script. After a rollback to a library that lacks a function of the catalog,
each query that needs it stops with `could not find function`; other queries are not affected.
