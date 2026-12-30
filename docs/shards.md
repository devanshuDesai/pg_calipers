# One table over several machines

Use this when the index no longer fits in the memory of one machine, or when one machine cannot serve the load of writes. If only the searches are
too many, do not split the table: add standbys, which search the same index, and have your application send searches to them. A standby can be a moment behind its primary.

pg_calipers does not split a table by itself. Either Citus splits it (an extension that spreads a table over several Postgres servers), or you do: each machine is
an ordinary Postgres with pg_calipers and a part of the rows. In both cases, first choose how the rows are split: by tenant, by id, or by topic.

| Split by | A search asks | Good for |
|---|---|---|
| tenant | one machine | searches that all name a tenant (or a user, a region) |
| id | all machines | an exact answer over all rows; few machines |
| topic | the machines with rows near the query | approximate searches over all rows on many machines |

## By tenant: each search asks one machine

If every search names a tenant, put each tenant on one machine and keep the list of who is where in your application. A search then costs what it costs on one
machine, and the capacity grows with the machines. The largest tenant must fit on one machine. Backup, failover and transactions stay those of an ordinary Postgres. Prefer this way.

## By id: each search asks all machines

Put a row on machine `id % n`. A search asks each machine for its k nearest rows at the same time, then keeps the k nearest of them all. If each machine's answer is
exact, so is the whole. (If rows at the end of the list have the same distance, any of them can come.) With `calipers.recall` below 1, each machine aims at the target on its own rows.

The application can do this with one connection a machine. A Postgres can also do it for the application: a coordinator, which holds no rows. It uses `dblink`,
which ships with Postgres. On each shard:

```sql shard
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_calipers;
CREATE TABLE items (id bigint PRIMARY KEY, embedding halfvec(768) NOT NULL);
CREATE INDEX items_embedding ON items USING calipers (embedding halfvec_cosine_ops);
```

On the coordinator, name each shard as a server. `options` sets the recall that each shard searches with:

```sql coordinator
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE SERVER shard0 FOREIGN DATA WRAPPER dblink_fdw OPTIONS (host '10.0.0.10', port '5432', dbname 'app', options '-c calipers.recall=0.99');
CREATE SERVER shard1 FOREIGN DATA WRAPPER dblink_fdw OPTIONS (host '10.0.0.11', port '5432', dbname 'app', options '-c calipers.recall=0.99');
CREATE USER MAPPING FOR CURRENT_USER SERVER shard0 OPTIONS (user 'app', password 'secret');
CREATE USER MAPPING FOR CURRENT_USER SERVER shard1 OPTIONS (user 'app', password 'secret');
CREATE TABLE shards (name text PRIMARY KEY);
INSERT INTO shards VALUES ('shard0'), ('shard1');
```

This function asks them all at once. It keeps one connection to each shard for the session, so use a pool of sessions:

```sql coordinator
CREATE FUNCTION nearest(q halfvec, k int) RETURNS TABLE (id bigint, distance float8) LANGUAGE plpgsql AS $f$
#variable_conflict use_column
DECLARE
  names text[] := ARRAY(SELECT s.name FROM shards s);  -- (read once: a change of the list during a search must not lose an answer)
  shard text;
  ids bigint[] := '{}';
  far float8[] := '{}';
BEGIN
  FOREACH shard IN ARRAY names LOOP
    IF NOT shard = ANY (coalesce(dblink_get_connections(), '{}')) THEN
      PERFORM dblink_connect(shard, shard);
      PERFORM dblink_exec(shard, 'PREPARE nearest(halfvec, int) AS SELECT id, embedding <=> $1 FROM items ORDER BY embedding <=> $1 LIMIT $2');
    END IF;
    IF dblink_send_query(shard, format('EXECUTE nearest(%L, %s)', q, k)) = 0 THEN
      RAISE EXCEPTION 'shard % did not take the query: %', shard, dblink_error_message(shard);
    END IF;
  END LOOP;
  FOREACH shard IN ARRAY names LOOP
    SELECT ids || coalesce(array_agg(t.id), '{}'), far || coalesce(array_agg(t.d), '{}') INTO ids, far
      FROM dblink_get_result(shard) AS t(id bigint, d float8);
    PERFORM * FROM dblink_get_result(shard) AS t(id bigint, d float8);  -- (empty: the connection is then free for the next search)
  END LOOP;
  RETURN QUERY SELECT u.id, u.d FROM unnest(ids, far) AS u(id, d) ORDER BY u.d, u.id LIMIT k;
EXCEPTION WHEN query_canceled OR OTHERS THEN
  -- (a shard is down, or the search was canceled: answers may still be on their way, so close every connection. The next search opens new ones)
  FOREACH shard IN ARRAY names LOOP
    IF shard = ANY (coalesce(dblink_get_connections(), '{}')) THEN
      PERFORM dblink_disconnect(shard);
    END IF;
  END LOOP;
  RAISE;
END $f$;
```

Then:

```sql
SELECT id, distance FROM nearest('[...]', 10);
```

If a shard is down, the search ends with an error. It does not give a short answer that looks whole. Give each shard a standby, and list both in `host` with
`target_session_attrs 'read-write'`.

For a filter, add a parameter to the prepared statement (`WHERE tenant = $3`) and make the column a key of each shard's index.

## With Citus

We tested the published pg_calipers 0.6.0 package with Citus 15.0.0 and pgvector 1.0.0 on Postgres 18: a coordinator and four workers, 100,000 rows, 16 shards, all on one computer that also did other work.

**Set up the cluster.** On every server, set `shared_preload_libraries = 'citus, pg_calipers'` and `wal_level = logical` (to move shards while writes go on), and make the three extensions. On the coordinator, call
`citus_set_coordinator_host` once, and `citus_add_node` for each worker. Then make the table there:

```sql
SET citus.shard_count = 16;   -- few large shards search with less work than many small ones; Citus's own default is 32
CREATE TABLE items (tenant int, id bigint, embedding halfvec(768) NOT NULL, PRIMARY KEY (tenant, id));
SELECT create_distributed_table('items', 'tenant', colocate_with => 'none');
CREATE INDEX ON items USING calipers (embedding halfvec_cosine_ops, tenant);

SELECT id FROM items WHERE tenant = 7 ORDER BY embedding <=> '[...]' LIMIT 10;   -- one shard
SELECT tenant, id FROM items ORDER BY embedding <=> '[...]' LIMIT 10;            -- every shard (two tenants can have the same id)
```

- Citus makes the index on each shard. For a search in this form it sent ORDER BY and LIMIT to the shards, each large enough shard used its index, and the coordinator merged. The planner
  can read a small or empty shard without the index. To see the plan of every shard: `SET citus.explain_all_tasks = on`,
  then EXPLAIN.
- Searches are exact, as without Citus, unless you set `calipers.recall` below 1. In our tests the exact searches found the same rows as a search of all rows outside the database.
- **Settings.** `SET calipers.recall` on the coordinator does not reach the workers. `ALTER ROLE app SET calipers.recall = 0.98` did (Citus can be set not to pass it on), for sessions that start after it: open your pooled
  connections again, and those of Citus to its workers. To see what a worker uses: `SELECT * FROM run_command_on_workers('SHOW calipers.recall')`, as that role.
  For one transaction, use `SET citus.propagate_set_commands = 'local'`, then `BEGIN` and `SET LOCAL calipers.recall = ...`.
- **To add a machine,** `citus_add_node`, then `citus_rebalance_start()`, and watch `citus_rebalance_status()`. Citus copies a shard by logical replication, builds its index at the new place, and stops writes to the shard for a moment at the
  change. Tables that share their split move together. Each needs a primary key or a replica identity, and the workers need free replication slots and disk.
- **What we saw.** We moved 4 shards (`citus_move_shard_placement`) and emptied a worker (`citus_drain_node`), while two clients repeated 150 searches whose right answer was known and one client added rows. In 12,403 searches during the
  moves: no wrong answer and no error. All rows that Postgres had confirmed were there at the end (4,030, of which 3,258 came during the moves). The 99th percentile went from 14 ms to about 80 ms. We did not test updates or deletes
  during a move.
- If a worker is down, a search that needs it ends with an error. A search for a tenant on another worker went on. Give each worker a standby for failover. Citus reads from the primaries unless you tell it otherwise, so a standby alone does not take
  searches off a busy worker.

We have not measured Citus over real machines.

## By topic: each search asks the machines near its query

In our tests a search cost about 0.6 ms or more on each shard, also when the shard had only 62,500 rows. So a search over 16 shards by id did about 10 times the work of a search in one table, at a recall of 0.99. (Exact
searches: only 2 times, 42 ms against 21 ms, because there the rows cost more than the shards.) If near rows are on the same shard, a search can ask only
the shards near its query.

This way is approximate, for two reasons. A near row can be on a shard that was not asked, and `calipers.recall` below 1 can miss a row on a shard that was. Even exact searches on each shard do not find the first kind: with 64 shards and the nearest
32 centers, exact shards gave a recall of 0.982. It also needs work that the other two ways do not: centers, a topic for each row, and a new split when the data changes. Choose it when searches over all rows cost too much by id.

1. Take a sample of the rows (60,000 of 1 million here) and cut it into about 1,000 groups with k-means. Keep the centers.
2. Pack the groups into as many topics as you have shards, near groups together, each with about the same number of rows.
3. Store each row with the topic of its nearest center.
4. To search, take the topics of the nearest 16 to 64 centers, then search the rows of those topics.

With Citus, `topic` is the column that splits the table. The centers can be an ordinary table on the coordinator, or live in your application:

```sql
CREATE TABLE centers (center halfvec(768) NOT NULL, topic int NOT NULL);
CREATE TABLE docs (topic int, id bigint, embedding halfvec(768) NOT NULL, PRIMARY KEY (topic, id));
SELECT create_distributed_table('docs', 'topic', colocate_with => 'none');
CREATE INDEX ON docs USING calipers (embedding halfvec_cosine_ops);

-- first the topics, for example {4,16,52}
SELECT array_agg(DISTINCT topic) FROM (SELECT topic FROM centers ORDER BY center <=> '[...]' LIMIT 32) near;
-- then the search with them as values: Citus must know them to leave out the other shards (EXPLAIN shows "Task Count")
SELECT topic, id FROM docs WHERE topic = ANY ('{4,16,52}') ORDER BY embedding <=> '[...]' LIMIT 10;
```

- **Which shard.** Citus places a topic by its hash, so two topics can share a shard. Choose the topic numbers with `get_shard_id_for_distribution_column('docs', n)`, one for each shard.
- **Ids.** Each `id` must be unique over all topics, and must not be used again after a delete. The primary key must hold `topic`, so Citus cannot check this. Use a sequence or a UUID. With an id that is unique only in its topic, a row that
  moves can meet another row with the same id, or replace it.
- **A new vector can need a new topic,** and Citus does not let you update the column that splits a table. Delete and insert in one transaction, and stop if there was nothing to delete, because another client can have moved or deleted
  the row. This function does both:

  ```sql
  CREATE FUNCTION move_doc(doc bigint, old_topic int, new_topic int, new_embedding halfvec) RETURNS void LANGUAGE plpgsql AS $f$
  BEGIN
    DELETE FROM docs WHERE topic = old_topic AND id = doc;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'row % is not in topic % any more', doc, old_topic;
    END IF;
    INSERT INTO docs VALUES (new_topic, doc, new_embedding);
  END $f$;
  ```

- **New centers need new topics for the old rows too.** Never change the centers alone: searches would then go to shards where the old rows are not. Make a second table with the new topics, and change the centers and the table together:
  - With a pause: stop the writes, fill the second table, compare the rows, check the recall, change the searches and the writes over, and let the writes go on.
  - With a short pause: record every insert, update and delete from before the copy begins, and keep applying them to the second table while you compare the rows and check the recall. Then stop the writes, wait for those that still run, apply
    the last changes, change over, and let the writes go on.
- **Check the recall** from time to time, against exact searches of all topics (`calipers.recall = 1` on the workers, no `WHERE topic`). It falls when new rows are unlike the sample.

**What it saves.** 1 million rows of 768 dimensions (Cohere), 200 queries, the 10 nearest, pg_calipers 0.6.1 on Postgres 18, all in memory. This is a calculation from the time of each shard, not a test of a cluster. The shards were tables on one machine,
asked one after another. The "work" is the mean time of the asked shards, added up. The "slowest shard" is the median time of the slowest one. Neither has the network, the merge, Citus itself, or the search for the nearest centers (0.5 ms in Postgres for 1,024 centers without an index).

| Layout | Shards asked | Recall | Work | Slowest shard |
|---|---:|---:|---:|---:|
| one table | 1 | 0.996 | 1.2 ms | 1.2 ms |
| 16 shards by id | 16 | 0.994 | 12.8 ms | 0.9 ms |
| 16 shards by topic, nearest 32 centers | 6.2 | 0.991 | 6.1 ms | 1.2 ms |
| 64 shards by topic, all asked | 64 | 0.993 | 53.8 ms | 1.6 ms |
| 64 shards by topic, nearest 64 centers | 21.6 | 0.993 | 20.2 ms | 1.5 ms |

- Topics save work. We did not measure the waiting time of a whole search. With 16 shards the slowest one took a little longer than by id. One table did the least work of all, so split only when one machine is not enough, and into few
  large shards.
- **Beside pgvector's HNSW** (`m = 16`, `ef_construction = 200`) on the same rows and shards. We took for each the cheapest setting we tried with a recall of 0.99 or more (by topic, 32 centers for pg_calipers and 64 for HNSW). HNSW did 5 to 9 times the work: 7.5 ms in one table, 63.9 ms on 16 shards by
  id, and 35.2 ms on 16 by topic. With 0.975 or more it did 3 to 5 times the work.
- **Hot shards.** Popular topics get more searches. Of 1,000 queries, the busiest of 16 shards got up to 1.8 times the mean number, and of 64, up to 2.3 times. Put a hot shard on a machine of its own, or split its topic in two.

## What it costs, and what it does not do

- Four shards of 250,000 rows, all on one machine, took 10.2 ms a search when asked at once and 39.5 ms when asked one after another (medians, exact
  searches, 768 dimensions). `postgres_fdw`, with the same search sent to each shard, took 46.3 ms: in the plan of this search it asked the shards in turn. We have not
  yet measured this over real machines.
- The slowest shard sets the time of each search. More shards make a slow one more likely.
- Each shard answers from its own snapshot. A search can see a write on one shard and miss a write of the same moment on another.
- Writes to two shards in one transaction: Citus commits them together, by two-phase commit. Without Citus the machines commit apart, and a crash between them can leave one write without the other. To prevent that you need `PREPARE
  TRANSACTION` and a coordinator that keeps its decision on disk and finishes the prepared transactions after a crash. If the shards may differ until a repair is done, keep a durable list of the writes, and repeat each until every shard has
  confirmed it. A write can be done although its confirmation was lost, so each must be safe to do twice (an upsert, or a check of an operation's id in the same transaction).
- Without Citus, to add a machine you move rows yourself. If you expect to grow, start with more shards than machines (16 databases on 4 machines, say). Then a new
  machine takes whole databases, by logical replication and a switch.
