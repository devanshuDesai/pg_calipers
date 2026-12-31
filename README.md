# pg_calipers

A Postgres index for pgvector columns. By default a search returns the same nearest rows that Postgres finds without an index, and does not read the whole table for them.
One setting trades some of those rows for speed.

It is an ordinary Postgres index: it follows transactions, crash recovery, replication, backups and row-level security. It works on Postgres 17 and 18, beside
[pgvector](https://github.com/pgvector/pgvector), whose types and operators it uses. The search itself is in the [`calipers`](https://github.com/devanshuDesai/calipers) library.

## Install

Each [release](https://github.com/devanshuDesai/pg_calipers/releases) has packages for Postgres 17 and 18, on x86-64 and ARM: a Debian package (for the Postgres of apt.postgresql.org, Debian,
Ubuntu and the official Docker images), and a tar file with an `install.sh` for other Linux systems with glibc 2.34 or newer. In a Dockerfile, put the release's number in place of VERSION:

```dockerfile
FROM pgvector/pgvector:pg18-trixie
ADD https://github.com/devanshuDesai/pg_calipers/releases/download/vVERSION/postgresql-18-pg-calipers_VERSION_amd64.deb /tmp/pg_calipers.deb
RUN dpkg -i /tmp/pg_calipers.deb && rm /tmp/pg_calipers.deb
```

You also need pgvector 0.8 or 1.0. The image above has it; for the Postgres of apt.postgresql.org, install `postgresql-18-pgvector`. Then, as a superuser, in each database:

```sql
CREATE EXTENSION pg_calipers CASCADE;  -- CASCADE also creates pgvector's extension, vector
```

To build it yourself, see [From source](#from-source). A managed Postgres usually does not let you add an extension: see
[what to do there](docs/switch.md#from-a-managed-postgres-keep-it-and-add-a-search-server).

## The first index

```sql
CREATE TABLE items (id bigint PRIMARY KEY, tenant_id int NOT NULL, embedding halfvec(768) NOT NULL);
```

Load your rows, then build the index. Name the operator class of your distance, and after the vector the columns that you filter by. (On a table in use, write `CREATE INDEX CONCURRENTLY`, so that
writes go on meanwhile.)

```sql
CREATE INDEX items_embedding ON items USING calipers (embedding halfvec_cosine_ops, tenant_id);
```

```sql
SELECT id FROM items ORDER BY embedding <=> $1 LIMIT 10;                      -- the 10 nearest rows
SELECT id FROM items WHERE tenant_id = 7 ORDER BY embedding <=> $1 LIMIT 10;  -- the 10 nearest rows of one tenant
```

| Distance | Operator | Operator class for `vector` | For `halfvec` | For `sparsevec` |
|---|---|---|---|---|
| Euclidean | `<->` | `vector_l2_ops` (default) | `halfvec_l2_ops` (default) | `sparsevec_l2_ops` (default) |
| Cosine | `<=>` | `vector_cosine_ops` | `halfvec_cosine_ops` | `sparsevec_cosine_ops` |
| Inner product | `<#>` | `vector_ip_ops` | `halfvec_ip_ops` | `sparsevec_ip_ops` |

`bit_hamming_ops` serves `bit` columns by Hamming distance (`<~>`).

A query uses the index only if its operator is that of the class, and if it sorts by the distance itself, ascending. `ORDER BY 1 - (embedding <=> $1) DESC` reads the whole table.

**Filter columns** can be integers, floats, `numeric`, booleans, dates, timestamps, `uuid`, `text`, enums, arrays and `jsonb`. [What each type can answer](docs/internals.md#filter-columns).
A filter on a column that is not in the index still gives the right rows, but can be much slower.

## The one setting that matters

Searches are exact until you set `calipers.recall`. Most applications want a little less than exact:

```sql
SET calipers.recall = 0.98;  -- find about 98% of the true nearest rows
```

On 1 million vectors of 768 dimensions, in memory, for one client:

| `calipers.recall` | Share of the true 10 nearest found | Median time |
|---|---|---|
| 1 (default) | all | 21.1 ms |
| 0.99 | 0.999 | 1.7 ms |
| 0.98 | 0.996 | 1.1 ms |
| 0.9 | 0.943 | 0.7 ms |

The setting is a target, measured on the index's own rows when it is built. It is not a promise for each query. [Check it on your own queries](docs/operations.md#check-the-recall).

To set it for an application, a superuser runs `ALTER ROLE app SET calipers.recall = 0.98`. It holds for new connections only, so reconnect your connection pool.

**If the column already has an HNSW index, do both before you build this one.** Postgres usually takes the calipers index as soon as it is built, and an exact search can be slower than what you have now.
[The guide](docs/switch.md#from-pgvector-in-place) builds the new index hidden, so that nothing changes until you say so.

The other settings have defaults that fit most users. If you run standbys, read [Before you go live](docs/operations.md#before-you-go-live) too: there one more setting matters.

## What to know before you use it

- **What an index does not hold.** Rows with a NULL vector, and under cosine rows with a zero vector, are not in the index, so a search does not return them.
- **Inner product can refuse a row.** An index with an `_ip_ops` class admits rows up to 1.1 times as long as the longest row at its build. A longer one makes the `INSERT` or `UPDATE` fail. If the lengths of your vectors
  vary, give more room: `WITH (norm_headroom = 2)`. More room makes searches slower. Cosine and Euclidean indexes have no such limit.
- **Disk.** The index is a small part in Postgres's own files, and a cache file under `$PGDATA/pg_calipers`: about 800 bytes a row at 768 dimensions. `pg_total_relation_size` does not count the cache file.
- **Memory.** Searches are fast when the cache file is in memory. From disk they are slower, and at 10 million vectors the slowest 5% can take longer than with some other indexes.
- **After a standby gets a new build** (`CREATE INDEX` or `REINDEX` on the primary), it makes its own cache file from the table. Until then its searches read the table or wait. The rows are right.
- **Size.** 10 million vectors is the largest index we measured. For more, [split the table](docs/shards.md).
- **Not there:** L1 and Jaccard distance, `sparsevec` of more than 16,000 dimensions, a GPU build, an index on object storage. [All known limits](docs/internals.md#not-yet).
- **Young.** The version is below 1.0. A new release can ask you to build your indexes again; its notes say so.

The [benchmark report](https://github.com/devanshuDesai/open-search-bench/blob/main/research/vec/REPORT.md) compares it with other indexes and stores, and says where it is slower than they are.

## More searches

```sql
CREATE TABLE photos (id bigint PRIMARY KEY, faces vector(512)[]);              -- a row can hold several vectors
CREATE INDEX photos_faces ON photos USING calipers (faces vector_set_cosine_ops);
CREATE TABLE people (name text PRIMARY KEY, embedding vector(512) NOT NULL);
```

```sql
SELECT id FROM photos ORDER BY faces <=> $1 LIMIT 10;                             -- by each photo's nearest face
SELECT id FROM photos WHERE faces ==> vquery('"Person A" AND "Person B"', 'people', 0.4);  -- photos with both people
```

- [`==>`](docs/internals.md#sets-and-) finds rows by named vectors with `AND`, `OR` and `AND NOT`.
- [MaxSim](docs/internals.md#maxsim) (`<<=>>`) ranks documents as ColBERT does.
- [Keyword and vector ranking together](docs/hybrid.md), with a second extension for BM25.

## Pages

| To | Read |
|---|---|
| choose settings | [`docs/settings.md`](docs/settings.md): each setting, its default, when to change it, and what it costs |
| run it in production | [`docs/operations.md`](docs/operations.md): standbys, backups, memory, monitoring, upgrades |
| move from pgvector or another store | [`docs/switch.md`](docs/switch.md): the steps, a tool that does them, the way back, and your features in SQL |
| search by words and by meaning | [`docs/hybrid.md`](docs/hybrid.md) |
| use several machines | [`docs/shards.md`](docs/shards.md) |
| know how it works, and what was measured | [`docs/internals.md`](docs/internals.md) |

## Upgrading

**From 0.5.0 or earlier, do not start here:** [first drop the extension](docs/operations.md#from-050-or-earlier), or searches and writes stop until you do. You then build the indexes again. (Up to 0.4.0 the extension was named pg_proven.)

From 0.6.0 on, install the new package on every server, standbys too. Restart those that have `pg_calipers` in `shared_preload_libraries`, the standbys first. Reconnect your connection pools. Only then run
`ALTER EXTENSION pg_calipers UPDATE` in each database of the primary. [The steps for each version](docs/operations.md#upgrading).

## From source

You need Postgres 17 or 18 with its development files, pgvector, Rust, and cargo-pgrx 0.20.1. For Postgres 18:

```bash
git clone https://github.com/devanshuDesai/pg_calipers && cd pg_calipers
cargo install --locked cargo-pgrx --version 0.20.1
cargo pgrx init --pg18 $(which pg_config)
cargo pgrx install --release --pg-config $(which pg_config)
```

For Postgres 17, change the last two commands:

```bash
cargo pgrx init --pg17 $(which pg_config)
cargo pgrx install --release --no-default-features --features pg17 --pg-config $(which pg_config)
```

`packaging/build.sh` makes the release's packages. The versions that the tests ran with, and how to run the tests, are in [Builds and tests](docs/internals.md#builds-and-tests).

## License

MIT OR Apache-2.0.
