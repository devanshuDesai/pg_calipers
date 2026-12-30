# Search by words and by meaning over one table

This is the shared guide of two extensions:

- [pg_bitbm25](https://github.com/devanshuDesai/bitbm25) ranks rows by their words, with exact BM25.
- pg_calipers ranks rows by their vectors.

One table can have an index of each. Neither needs the other. Each has its own files and format, and you install, update and rebuild each by itself. A row and both of
its index entries commit together, so no second store has to be kept up to date.

pg_bitbm25 has no release yet. Build it from its repository, for the same Postgres (17 or 18). Only a superuser can create either extension.

| To find | Use |
|---|---|
| the best rows by words and meaning together | [`hybrid_search`](#a-ready-function-hybrid_search) |
| the nearest rows that hold a word | [`id = ANY (...)`](#the-nearest-rows-among-those-with-a-word) |
| rows with a word and a vector near a name | [`==>` twice](#rows-with-a-word-and-a-vector-near-a-name) |

## Set up

```sql setup
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_calipers;
CREATE EXTENSION IF NOT EXISTS pg_bitbm25;
CREATE TABLE docs (id bigint PRIMARY KEY, tenant int NOT NULL, body text NOT NULL, embedding halfvec(768));
CREATE INDEX docs_words ON docs USING bitbm25 (body, tenant) WITH (positions = true);
CREATE INDEX docs_embedding ON docs USING calipers (embedding halfvec_cosine_ops, tenant, id);
```

`positions = true` lets a search find `wi-fi` as `wi` with `fi` next to it, and find text without spaces, such as Japanese. Without it such a search gives an error. For English text, also add
`stemmer = 'en'`, so that `run` finds `running`.

## A ready function: `hybrid_search`

Copy both functions into your database, and change the names of the table and its columns to yours. If your roles use different search paths, write the schema before
each name (`public.docs`, `public.any_word`):

```sql function
CREATE FUNCTION any_word(words text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT '[' || string_agg(bitbm25.maybe_quote(word), ' ') || ']'
  FROM regexp_split_to_table(words, '\s+|,(?!\d)') word WHERE word <> ''  -- (1,000 stays one word)
$$;

CREATE FUNCTION hybrid_search(
  for_tenant int, query_text text, query_embedding halfvec, match_count int DEFAULT 10,
  text_weight float8 DEFAULT 1, vector_weight float8 DEFAULT 1, candidates int DEFAULT 50
) RETURNS TABLE (id bigint, score float8, text_rank bigint, vector_rank bigint)
LANGUAGE sql STABLE PARALLEL SAFE AS $$
  WITH by_text AS (
    SELECT t.id, row_number() OVER (ORDER BY t.score DESC, t.id) AS rank
    FROM (SELECT d.id, bitbm25.score(d.ctid) AS score FROM docs d
          WHERE d.body ==> any_word(query_text) AND d.tenant = for_tenant
          ORDER BY score DESC, d.id LIMIT greatest(candidates, match_count)) t
  ), by_vector AS (
    SELECT v.id, row_number() OVER (ORDER BY v.distance, v.id) AS rank
    FROM (SELECT d.id, d.embedding <=> query_embedding AS distance FROM docs d
          WHERE d.tenant = for_tenant
          ORDER BY d.embedding <=> query_embedding LIMIT greatest(candidates, match_count)) v
    WHERE v.distance < 'NaN'  -- (leaves out a row with no vector, or with a zero vector)
  )
  SELECT id, coalesce(text_weight / (60 + t.rank), 0) + coalesce(vector_weight / (60 + v.rank), 0) AS score, t.rank, v.rank
  FROM by_text t FULL JOIN by_vector v USING (id)
  ORDER BY score DESC, id LIMIT match_count
$$;
```

Give it the user's words as they typed them, and the vector of the same words from your model:

```sql use
PREPARE search(int, text, halfvec) AS
SELECT d.id, d.body, h.score, h.text_rank, h.vector_rank
FROM hybrid_search($1, $2, $3) h JOIN docs d ON d.id = h.id AND d.tenant = $1 ORDER BY h.score DESC, d.id;
```

**How it ranks.** BM25 scores and distances have different scales, so the function adds up ranks instead: a row gets `1 / (60 + rank)` from each of the two lists that it is in
(reciprocal rank fusion). `text_rank` and `vector_rank` tell where a row came from. NULL means that it is not among the first rows of that list: `candidates` of them, or `match_count` if
that is more. BM25 weighs a word by how rare it is in the whole table, all tenants together.

**What it does with odd input**

- A row needs only one of the words. In the text list, rows with more of them, or with rarer ones, tend to rank higher.
- Brackets, quotes and words such as `AND` in the user's text are plain text. They cannot break the search or change its meaning.
- With no words (NULL, empty, or only punctuation) the vector alone decides. With no vector (NULL, or all zeros) the words alone decide.
- `for_tenant` has no default. A NULL tenant gives no rows, never the rows of all tenants.

**To change it**

- **No tenants:** in the function, take out `for_tenant int, `, ` AND d.tenant = for_tenant` and `WHERE d.tenant = for_tenant`. Then call it with the words and the vector only,
  and take the tenant out of the join and the indexes.
- **More filters:** add the same condition to both inner queries. If an index supports the column's type (see the documents of each extension), add the column to that index
  too. It then filters by itself, for the conditions that it supports. Else Postgres checks the rows that the index finds.
- **One list matters more:** `text_weight => 2`, for example. A weight of 0 does not take a list out: its rows can still fill the last places, with a score of 0. To take a list
  out, give NULL as its text or its vector.
- **Fewer loose matches:** in place of `any_word(query_text)`, write `('AT LEAST 33% OF ' || any_word(query_text))`. The text list then takes only rows with 33% of the words. The
  vector list still brings its own rows.
- **Users who know the query language:** write `query_text` in place of `any_word(query_text)`. Then `cat AND NOT "house cat"` works, and wrong syntax gives an error.
- **Other vector types:** `vector` in place of `halfvec` works the same way.

**Exact or faster.** The text list is always exact. `calipers.recall` sets the vector list: 1, the default, is exact, and `SET calipers.recall = 0.98` is faster on a large table.
(`calipers.probes`, if you set it, goes before `calipers.recall`.) Among rows at the same distance, the order is free: if such a group is cut at the end of the vector list,
any of its rows can be in the list.

**Speed.** Medians in ms on 100,000 rows (768 dimensions, 40 made-up words a row, 5 words a query, one client, prepared statements, 4 virtual processors):

| Search | Postgres 18 | Postgres 17 |
|---|---:|---:|
| one tenant of 2,000 rows, exact | 3.4 | 3.4 |
| all rows, exact | 7.5 | 7.3 |
| all rows, `calipers.recall = 0.98` | 3.6 | 3.1 |

Text of thousands of different words, such as a pasted page, takes longer: 5,000 words took 0.4 s. Set a limit in your application.

## The nearest rows among those with a word

```sql among
PREPARE among(text, halfvec) AS
SELECT id FROM docs WHERE id = ANY (ARRAY(SELECT id FROM docs WHERE body ==> $1)) ORDER BY embedding <=> $2 LIMIT 10;
```

The keyword index finds the ids, and the vector index, which has `id` as a column, searches only those rows. At `calipers.recall` 1 the answer is exact.

The shorter `WHERE body ==> $1 ORDER BY embedding <=> $2` gives rows at the same distances, but Postgres then sorts every matching row by distance.

This example searches the rows of all tenants. For one tenant, add `AND tenant = $3` to the outer query and to the inner one.

`$1` is a query in the query language of pg_bitbm25. For the words of a user, pass `any_word(words)`. When fewer than 10 rows with a vector match, a row with no vector or
a zero vector comes last or not at all: that depends on the plan. To leave out such rows always, add `AND (embedding <=> $2) < 'NaN'` to either form.

Medians in ms on 200,000 rows, one client, other jobs on the machine:

| matching rows | `body ==> $1`, sorted | `id = ANY (...)` | of that, the keyword search |
|---:|---:|---:|---:|
| 20 | 0.24 | 0.45 | 0.16 |
| 200 | 0.58 | 0.63 | 0.27 |
| 2,000 | 6.1 | 2.5 | 1.0 |
| 19,809 (two runs) | 48, 49 | 17, 20 | 13, 22 |

So use the shorter form only where a few hundred rows match at most. The same `id = ANY (...)` form takes the rows of any other index as the filter, such as one of PostGIS.

## Rows with a word and a vector near a name

`==>` is an operator of both extensions: on text, pg_bitbm25 answers it, and on a column of vector sets (`vector[]`), pg_calipers does. One query can use both, and Postgres
reads both indexes in one plan:

```sql
SELECT id FROM photos WHERE caption ==> 'beach' AND faces ==> vquery('ann', 'people', 0.4);
```

**Do not write `AND NOT` before the `faces` condition in such a query, unless you first run `SET bitbm25.enable_index_probe = off`.** With the setting on, its default, pg_bitbm25 0.1.1 can
lose the `NOT`, and the query then gives wrong rows. This is a fault of pg_bitbm25, not yet corrected there. `NOT` inside one `vquery` (`'ann AND NOT bob'`) is not affected.
`tests/once.py` X98 checks both forms, the `AND NOT` with the setting off.

## Operations

- **Backup, standbys, recovery.** Both indexes are written to the WAL and work with `pg_basebackup`, streaming replication and point-in-time recovery. Each also keeps
  files that it can make again, `pg_calipers` and `bitbm25_cache` in the data directory. For a standby made by `pg_rewind` or from a file-system snapshot, read
  pg_bitbm25's `docs/operations.md` first.
- **Update.** One extension at a time: install its files, restart Postgres, then `ALTER EXTENSION ... UPDATE`.
- **Rebuild.** `REINDEX INDEX CONCURRENTLY` on either index. Searches by the other go on.

`tests/once.py` X92 runs the SQL on this page, compares `hybrid_search` with a fusion made outside the database, gives it odd input, then checks both indexes against the table after a kill of the server under writes and on a standby.
