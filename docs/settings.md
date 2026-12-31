# Settings

Most users set one thing: `calipers.recall`. If you run standbys, set `calipers.preload` too. The defaults of the rest fit most servers, so read their tables only when you have a reason.

A test (`tests/docs.py`) compares the tables on this page with the extension: each setting, its default, and how it takes effect.

## The few that matter

### `calipers.recall`: how much of the true answer a search must find

The default, `1`, is an exact search. A value below 1 is a target: `0.98` aims at 98% of the true nearest rows, and takes about a twentieth of the time on 1 million rows.

```sql
ALTER ROLE app SET calipers.recall = 0.98;  -- for each new session of one application
SET calipers.recall = 0.98;                 -- for this session
BEGIN; SET LOCAL calipers.recall = 1; COMMIT;  -- for one transaction, when it must be exact
```

Run `ALTER ROLE` as a superuser. A role can do it for itself after a superuser allows it:

```sql
GRANT SET ON PARAMETER calipers.recall TO app;
```

Start with 0.98, then [measure the recall on your own queries](operations.md#check-the-recall). Set a higher target if your queries are not like your rows (short questions against long texts, for example).
An index of [sets of vectors](internals.md#sets-and-) does not use this setting. Its searches are exact unless you set `calipers.probes` or `calipers.maxsim_depth`.

### `calipers.preload`: standbys that are ready before the first query

A standby makes its own cache files. With `calipers.preload`, it makes them as soon as it needs them, not when the first query asks. It also checks each cache file for damage once a day. In `postgresql.conf`, on each server, then restart:

```ini
shared_preload_libraries = 'pg_calipers'  # add it to the names that are there
calipers.preload = on
max_worker_processes = 18                 # Postgres's default is 8: add 10 to what you have
```

Restart the standbys before the primary: a standby must have at least the `max_worker_processes` of its primary.

### `calipers.hide_indexes`: try a new index beside an old one

Postgres does not use the indexes that you name here. You can so compare a calipers index with your HNSW index, change over, and go back, and drop neither. [The guide](switch.md#from-pgvector-in-place) has the steps.

```sql
SET calipers.hide_indexes = 'items_hnsw';  -- in this session, search as if items_hnsw was not there
```

### Postgres's own settings that count here

| Setting | Why |
|---|---|
| `max_parallel_maintenance_workers` | An index build uses this many threads and one more (3 by default). More threads build faster. `max_parallel_workers` and `calipers.max_build_threads` limit them. |
| `max_worker_processes` | Folds, rebuilds and checks run in background workers. If none is free, an insert can have to do the work itself, or a search can have to read the table. |
| `shared_buffers` | The cache files are not in it: the operating system keeps them in its page cache. Do not give all memory to `shared_buffers`. |
| `max_pred_locks_per_transaction` | Only if you use `SERIALIZABLE` transactions: set it to `1024` and restart. With the default of 64, most transactions that search and write can fail and must be tried again (62% in one test at `calipers.recall = 0.95`, 5% with 1024). It does not help an exact search: without an `=` or `IN` filter on a column of the index, that one locks the whole index, so more transactions fail and must be tried again. `calipers.recall` below 1 avoids this, but a search can then miss rows. [Details](internals.md#serializable). |
| `work_mem`, `hash_mem_multiplier` | Their product limits the memory of `==>` and MaxSim searches (there is a floor of 256 MB for both). |

## How to read the tables

| Takes effect | How you set it | When it holds |
|---|---|---|
| session | `SET`, `SET LOCAL`, `ALTER ROLE`, `ALTER DATABASE`, or `postgresql.conf` | At once with `SET`. `ALTER ROLE` and `ALTER DATABASE` count from the next connection, and need a superuser (or `GRANT SET ON PARAMETER`). |
| superuser | the same, but only a superuser can | the same |
| reload | `postgresql.conf` or `ALTER SYSTEM` | after `SELECT pg_reload_conf()` |
| restart | `postgresql.conf` or `ALTER SYSTEM` | after a restart of the server |

A standby does not get settings from its primary. Set them on each server.

`SHOW calipers.recall` can say `unrecognized configuration parameter` in a new session. The settings exist once the session has loaded the extension: after its first query on a table with a calipers index, after `LOAD 'pg_calipers'` (for a superuser),
or from the start if `shared_preload_libraries` has it. `SET` works before that too.

## Searches

| Setting | Default | Takes effect | When to change it | What it costs |
|---|---|---|---|---|
| `calipers.recall` | `1` | session | Almost always: see above. | Below 1, a search can miss rows. A higher target takes longer. |
| `calipers.probes` | `0` | session | You want to choose the work of a search yourself. It is the number of lists to read (an index has one for every 64 rows). `0` leaves the choice to `calipers.recall`. If it is above 0, `calipers.recall` has no effect. | Few lists: fast, and more rows are missed. |
| `calipers.tail` | `0.5` | session | Only with `calipers.probes`. `0.35` with more lists makes the slowest searches faster up to about 0.98 recall. `1` gives the highest recall for a number of lists. | Lower values drop more rows of each list without proof. |
| `calipers.hedge` | `0.4` | session | Only with `calipers.probes`. Raise it to miss fewer near rows. | Postgres checks a few more rows in the table. |
| `calipers.k` | `0` | session | The number of rows a search prepares for. `0` takes the query's `LIMIT` (10 if there is none). Set it for a cursor that reads many rows. | Too high: each search does more than it needs. Too low: it searches again. |
| `calipers.maxsim_depth` | `0` | session | MaxSim only. Stops the search for each query vector after this many rows. `0` is no limit. | Rows are missed, and a query can return fewer rows than its `LIMIT`. |
| `calipers.half_basis` | `auto` | session | `off` saves memory with many connections and vectors of more than 1,024 dimensions. | With `off`, approximate searches of such vectors take 1.2 to 1.4 times as long. With `on` or `auto`, each connection keeps a copy: 3.8 MB at 1,536 dimensions, 17 MB at 3,072. |
| `calipers.int16_basis` | `on` | session | Only to compare. `off` ignores the index's 16-bit copy (see the option `int16_basis`). | `off` loses what the copy saves: up to 21% of the CPU of a filtered search. |
| `calipers.prefetch` | `auto` | session | `on` if the cache files never fit in memory. | A system call for each row that a search looks at. `auto` pays it only in sessions that wait for the disk. |

## Plans

| Setting | Default | Takes effect | When to change it | What it costs |
|---|---|---|---|---|
| `calipers.hide_indexes` | `''` | session | To try, change or go back between two indexes: see above. | A hidden index still slows each write, as any index does. |
| `calipers.rewrite_policies` | `on` | session | Only to compare. It lets the index answer row-level security policies of the form `tenant_id IN (SELECT ...)` or `EXISTS (...)`. | With `off`, such searches are much slower, and can miss more rows. |
| `calipers.skip_unread_distance` | `on` | session | Only to compare. It does not compute a distance that the query does not show. | `off` loses what it saves: about 5% of the CPU of a search. |
| `calipers.skip_rank_sort` | `on` | session | `off` if you read a query with `row_number()` over the distance backward through a cursor. | With `off`, a query that sorts by such a number reads the whole table. |

## Writes and memory

| Setting | Default | Takes effect | When to change it | What it costs |
|---|---|---|---|---|
| `calipers.background_fold` | `on` | session | Leave it on. A *fold* moves new rows into the cache file. | With `off`, the insert that starts a fold waits for all of it. |
| `calipers.max_fold_workers` | `2` | reload | Raise it if many tables take writes at once. | Each one uses a slot of `max_worker_processes`, CPU and disk. |
| `calipers.reindex_growth` | `4` | reload | The extension runs `REINDEX CONCURRENTLY` by itself when an index has this many times the rows of its last build, or when its rows have changed much. `0` turns that off: then run it yourself, in a quiet hour. Other values must be at least 2. | With `0`, searches become slower as the table grows. And after a large load into an empty table or partition, **each search can read the whole table until you run `REINDEX`**: `calipers_table_reads` lists such an index. With the default, a rebuild can start at any hour. |
| `calipers.max_build_threads` | `0` | reload | Limits the threads of one build, so that it leaves CPU for your queries. `0` is the number of cores. | A lower limit makes builds slower. |
| `calipers.delta_memory` | `64MB` | session | Lower it if many connections search many small partitions. | Too low: a session reads new rows again from the index's pages. |
| `calipers.filter_order_memory` | `64MB` | session | Raise it if searches name a different tenant each time and the table has more than about 12 million rows. `0` turns it off. | Memory in each connection, kept until it ends. |

## Cache files

| Setting | Default | Takes effect | When to change it | What it costs |
|---|---|---|---|---|
| `calipers.cache_dir` | `''` | restart | Puts the cache files in another directory: a faster disk, or an encrypted one. By default they are in `$PGDATA/pg_calipers`. [The directory must be safe](internals.md#checksums): owned by the server's user, and not writable by others. | A base backup does not copy the files there. In a memory file system they take memory that cannot be freed. Old files stay where they were. |
| `calipers.cache_in_backups` | `on` | reload | `off` makes base backups smaller by the size of the cache files. It counts for new files: those already written stay in backups until a fold or a rebuild replaces them. | With `off`, a restored server first makes each cache again, about 3 minutes for 10 million rows. |
| `calipers.replaced_cache_keep` | `1h` | reload | After a fold the old file stays this long, for a backup that is copying it. Raise it if your backups take longer. Lower it if the disk is small. | The disk holds each cache twice in this time. With `0`, a restored server may have to make a cache again. |
| `calipers.erase_removed` | `off` | reload | `on` if deleted rows must leave the index's files at the next `VACUUM`. Set it on each server. [What it does not remove](internals.md#data-at-rest-and-what-a-delete-leaves). | Each such `VACUUM` writes the whole cache file again. |

## Standbys, restores and checks

| Setting | Default | Takes effect | When to change it | What it costs |
|---|---|---|---|---|
| `calipers.preload` | `off` | restart | `on` for each standby, and for each server that can become one. It needs `pg_calipers` in `shared_preload_libraries`, and does not exist without it. | A few background workers. |
| `calipers.verify_interval` | `1d` | reload | How often each cache file is read whole and checked, with `calipers.preload` on. `0` is never. | Reads of the disk: see the next row. |
| `calipers.verify_io_limit` | `64MB` | reload | How much that check reads a second. `0` is no limit. | Low: the check takes longer. High: it competes with your queries. |
| `calipers.max_check_workers` | `2` | reload | Raise it if the server has many databases. | Each uses a slot of `max_worker_processes`. |
| `calipers.rebuild_wait` | `-1` | session | What a search does while its server makes the cache again. `-1`: `calipers.rebuild_passes` of them read the table, the others wait. `0`: all read the table. `30s`, say: each waits that long, then reads the table. The default fits a busy server. | A search that waits can pass its `statement_timeout`, and then ends with an error. Searches that read the table take CPU from the rebuild. |
| `calipers.rebuild_passes` | `1` | reload | With `calipers.rebuild_wait` at `-1`: how many searches of one index may read the table at once. | More of them make the rebuild slower. |
| `calipers.max_rebuild_workers` | `2` | reload | Raise it if a restored server has many indexes to make again. | Each uses a slot of `max_worker_processes`, CPU and disk. |
| `calipers.rebuild_threads` | `0` | reload | Threads for one rebuild of a cache. `0` takes `max_parallel_maintenance_workers` and one more. | More threads take CPU from queries. |
| `calipers.view_rows_max` | `2000000` | reload | Leave it. On a standby that follows many folds, it is the largest index for which a search itself works out which rows were removed. | Above it, searches can wait for a worker. |
| `calipers.recalibrate_timeout` | `30min` | superuser | The longest time to measure recall again after an automatic rebuild (see `calibrate_with`). `0` is no limit. Set it in `postgresql.conf`: only a background worker uses it, so `SET` in your session does nothing. | The measurement keeps a transaction open. |

Two more are not for you to set: `calipers.version` shows the version of the library that this session runs, and `calipers.inject_fault` makes tests fail on purpose (it does nothing on an ordinary server).

## Options of an index

Give them in `CREATE INDEX ... WITH (name = value)`, or change them:

```sql
ALTER INDEX items_embedding SET (sketch_dims = 256);
REINDEX INDEX CONCURRENTLY items_embedding;  -- most options count only from the next build
```

On a partitioned table, `ALTER INDEX` works on the index of each partition, not on the table's.

Two of them count without a build: `calibrate_with` and `calibrate_k`, from the next measurement. The defaults fit most indexes.

| Option | Default | When to change it | What it costs |
|---|---|---|---|
| `lists` | `0` | `0` makes one list for every 64 rows. Fewer lists build faster on very large tables. | The extension then does not rebuild the index because it grew. |
| `sketch_dims` | `0` | `256` for tables of many millions of rows. `384` if the cache does not stay in memory, or if the slowest searches matter most. `0` lets the build choose (192 for a 768-dimension set that we measured). | More work for each search in memory: 10% to 25% on 1 million rows with `256`. |
| `build_threads` | `0` | A number of threads for this index's build. `0` takes `max_parallel_maintenance_workers` and one more. | CPU during the build. |
| `norm_headroom` | `1.1` | Inner product only. A new row can be this many times as long as the longest row at the build. A longer row is refused: the `INSERT` or `UPDATE` fails. Set `2` if lengths vary, and on a logical replication subscriber. | More room makes searches slower. |
| `calibrate_with` | not set | A query that returns a sample of your real searches. After each automatic rebuild, the extension measures recall on them. [Details](operations.md#check-the-recall). | One exact search and some approximate ones for each sample. |
| `calibrate_k` | `10` | The `LIMIT` that `calibrate_with` measures for. | Nothing. |
| `read_checks` | `true` | Leave it on. A search checks each part of the cache file that it reads, so a damaged disk cannot give wrong rows. | 1% to 8% of the time of a search without a filter. |
| `int16_basis` | `true` | Leave it on. It keeps a 16-bit copy of a matrix in the cache file, which saves CPU. Only an index built on x86 has it. | 0.8 MB of disk at 768 dimensions. |
| `codes_in_pages` | `false` | `true` if a standby must search at full speed at once after a `REINDEX`. | Twice the disk, twice the backup, and WAL as large as the cache. |
| `four_bit_levels` | `false` | `true` if the cache is a little too large for the memory or the disk: it becomes 12% smaller. | Searches in memory take 4% to 12% longer. |
| `coded_dims` | `0` | For a smaller cache: `384` made it 17% smaller for a 768-dimension set. `0` lets the build choose. | Postgres reads more rows of the table for each search. |

The measurements behind these numbers are in [How pg_calipers works](internals.md). The figures come from our test data and machines. Yours will differ.
