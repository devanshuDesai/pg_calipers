-- pg_calipers 0.6.0 to 0.6.1: ALTER EXTENSION pg_calipers UPDATE;
\echo Use "ALTER EXTENSION pg_calipers UPDATE TO '0.6.1'" to load this file. \quit

-- The planner's estimate of the rows ==> keeps, asked of a sample of the index's rows (it was 1 in 1,000 for
-- every query), and what a call of ==> costs.
CREATE FUNCTION calipers_vquery_sel(internal, oid, internal, integer) RETURNS float8
    STABLE STRICT PARALLEL SAFE LANGUAGE c AS 'MODULE_PATHNAME', 'calipers_vquery_sel_wrapper';
ALTER OPERATOR @extschema@.==> (@extschema:vector@.vector, @extschema@.vquery) SET (RESTRICT = @extschema@.calipers_vquery_sel);
ALTER FUNCTION @extschema@.calipers_vquery_matches(@extschema:vector@.vector, @extschema@.vquery) COST 500;
ALTER OPERATOR @extschema@.==> (@extschema:vector@.vector[], @extschema@.vquery) SET (RESTRICT = @extschema@.calipers_vquery_sel);
ALTER FUNCTION @extschema@.calipers_vquery_matches(@extschema:vector@.vector[], @extschema@.vquery) COST 500;
ALTER OPERATOR @extschema@.==> (@extschema:vector@.vector, @extschema@.vquery_l2) SET (RESTRICT = @extschema@.calipers_vquery_sel);
ALTER FUNCTION @extschema@.calipers_vquery_l2_matches(@extschema:vector@.vector, @extschema@.vquery_l2) COST 500;
ALTER OPERATOR @extschema@.==> (@extschema:vector@.vector[], @extschema@.vquery_l2) SET (RESTRICT = @extschema@.calipers_vquery_sel);
ALTER FUNCTION @extschema@.calipers_vquery_l2_matches(@extschema:vector@.vector[], @extschema@.vquery_l2) COST 500;

-- vquery(query, dictionary, radius) looks the names up once a statement, not once a row: the lookup is a function of
-- its own, and the function users call remembers its answer.
CREATE FUNCTION calipers_vquery_lookup(query text, dictionary regclass, radius float8) RETURNS @extschema@.vquery
    STABLE LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
-- (q is a record: a variable of the type @extschema@.vquery would be looked up by that name as the function is
-- compiled, before the schema's check below: red team round 36, V1)
DECLARE q record; wanted text[];
BEGIN
    -- (the schema this function names, by name, must still be pg_calipers's: red team round 35, U5)
    IF '@extschema@'::pg_catalog.regnamespace IS DISTINCT FROM (SELECT e.extnamespace FROM pg_catalog.pg_extension e WHERE e.extname OPERATOR(pg_catalog.=) 'pg_calipers') THEN
        RAISE EXCEPTION 'pg_calipers: the schema pg_calipers was installed in was renamed, or another schema took its name; its functions name that schema, so they refuse to run'
            USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;
    -- (a table, not a view, whose code would run as you (red team round 36, V5); and with no row security
    -- of another role's, whose policies would too)
    IF (SELECT c.relkind NOT IN ('r', 'p') OR (c.relrowsecurity AND c.relowner <> (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = current_user)
                                                AND NOT (SELECT r.rolsuper OR r.rolbypassrls FROM pg_catalog.pg_roles r WHERE r.rolname = current_user))
          FROM pg_catalog.pg_class c WHERE c.oid = dictionary) THEN
        RAISE EXCEPTION 'the dictionary % must be a table (not a view), with no row security of another role''s', dictionary
            USING ERRCODE = 'wrong_object_type';
    END IF;
    -- (the dictionary's columns of the types the query below reads without a cast of its owner's: a
    -- CREATE CAST of the table's owner for its own type would run as you: red team round 35, U6)
    IF coalesce((SELECT a.atttypid IN ('pg_catalog.text'::pg_catalog.regtype, 'pg_catalog.varchar'::pg_catalog.regtype,
                                       'pg_catalog.name'::pg_catalog.regtype, 'pg_catalog.bpchar'::pg_catalog.regtype)
                   FROM pg_catalog.pg_attribute a WHERE a.attrelid = dictionary AND a.attname = 'name' AND NOT a.attisdropped), false) IS NOT TRUE
       OR coalesce((SELECT a.atttypid = (SELECT t.oid FROM pg_catalog.pg_type t JOIN pg_catalog.pg_extension e ON e.extnamespace = t.typnamespace
                                         WHERE e.extname = 'vector' AND t.typname = 'vector')
                      FROM pg_catalog.pg_attribute a WHERE a.attrelid = dictionary AND a.attname = 'embedding' AND NOT a.attisdropped), false) IS NOT TRUE THEN
        RAISE EXCEPTION 'vquery: % must have a column name of type text (or varchar, name or char) and a column embedding of type vector', dictionary
            USING ERRCODE = 'datatype_mismatch';
    END IF;
    wanted := @extschema@.vquery_terms(query);
    EXECUTE format('SELECT $1 AS query, array_agg(name::text) AS names, array_agg(embedding) AS vectors, $2 AS radius FROM %s WHERE name::text = ANY($3)', dictionary)
        INTO q USING query, radius, wanted;
    IF coalesce(array_length(q.names, 1), 0) < array_length(wanted, 1) THEN
        RAISE EXCEPTION 'vquery: % has no embedding for %', dictionary, (SELECT string_agg(w, ', ') FROM unnest(wanted) w WHERE w <> ALL (coalesce(q.names, '{}')));
    END IF;
    RETURN q;
END $$;
CREATE OR REPLACE FUNCTION @extschema@.vquery(query text, dictionary regclass, radius float8) RETURNS @extschema@.vquery
    STABLE STRICT LANGUAGE c AS 'MODULE_PATHNAME', 'calipers_vquery_of_wrapper';
CREATE FUNCTION calipers_vquery_l2_lookup(query text, dictionary regclass, radius float8) RETURNS @extschema@.vquery_l2
    STABLE LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
-- (q is a record: a variable of the type @extschema@.vquery_l2 would be looked up by that name as the function is
-- compiled, before the schema's check below: red team round 36, V1)
DECLARE q record; wanted text[];
BEGIN
    -- (the schema this function names, by name, must still be pg_calipers's: red team round 35, U5)
    IF '@extschema@'::pg_catalog.regnamespace IS DISTINCT FROM (SELECT e.extnamespace FROM pg_catalog.pg_extension e WHERE e.extname OPERATOR(pg_catalog.=) 'pg_calipers') THEN
        RAISE EXCEPTION 'pg_calipers: the schema pg_calipers was installed in was renamed, or another schema took its name; its functions name that schema, so they refuse to run'
            USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;
    -- (a table, not a view, whose code would run as you (red team round 36, V5); and with no row security
    -- of another role's, whose policies would too)
    IF (SELECT c.relkind NOT IN ('r', 'p') OR (c.relrowsecurity AND c.relowner <> (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = current_user)
                                                AND NOT (SELECT r.rolsuper OR r.rolbypassrls FROM pg_catalog.pg_roles r WHERE r.rolname = current_user))
          FROM pg_catalog.pg_class c WHERE c.oid = dictionary) THEN
        RAISE EXCEPTION 'the dictionary % must be a table (not a view), with no row security of another role''s', dictionary
            USING ERRCODE = 'wrong_object_type';
    END IF;
    -- (the dictionary's columns of the types the query below reads without a cast of its owner's: a
    -- CREATE CAST of the table's owner for its own type would run as you: red team round 35, U6)
    IF coalesce((SELECT a.atttypid IN ('pg_catalog.text'::pg_catalog.regtype, 'pg_catalog.varchar'::pg_catalog.regtype,
                                       'pg_catalog.name'::pg_catalog.regtype, 'pg_catalog.bpchar'::pg_catalog.regtype)
                   FROM pg_catalog.pg_attribute a WHERE a.attrelid = dictionary AND a.attname = 'name' AND NOT a.attisdropped), false) IS NOT TRUE
       OR coalesce((SELECT a.atttypid = (SELECT t.oid FROM pg_catalog.pg_type t JOIN pg_catalog.pg_extension e ON e.extnamespace = t.typnamespace
                                         WHERE e.extname = 'vector' AND t.typname = 'vector')
                      FROM pg_catalog.pg_attribute a WHERE a.attrelid = dictionary AND a.attname = 'embedding' AND NOT a.attisdropped), false) IS NOT TRUE THEN
        RAISE EXCEPTION 'vquery_l2: % must have a column name of type text (or varchar, name or char) and a column embedding of type vector', dictionary
            USING ERRCODE = 'datatype_mismatch';
    END IF;
    wanted := @extschema@.vquery_terms(query);
    EXECUTE format('SELECT $1 AS query, array_agg(name::text) AS names, array_agg(embedding) AS vectors, $2 AS radius FROM %s WHERE name::text = ANY($3)', dictionary)
        INTO q USING query, radius, wanted;
    IF coalesce(array_length(q.names, 1), 0) < array_length(wanted, 1) THEN
        RAISE EXCEPTION 'vquery_l2: % has no embedding for %', dictionary, (SELECT string_agg(w, ', ') FROM unnest(wanted) w WHERE w <> ALL (coalesce(q.names, '{}')));
    END IF;
    RETURN q;
END $$;
CREATE OR REPLACE FUNCTION @extschema@.vquery_l2(query text, dictionary regclass, radius float8) RETURNS @extschema@.vquery_l2
    STABLE STRICT LANGUAGE c AS 'MODULE_PATHNAME', 'calipers_vquery_l2_of_wrapper';

-- An index scan for a zero query under cosine now gives rows, with NaN for their distance, as pgvector's indexes do (it gave
-- none): the functions that measure an index leave such a query out, as before.
DO $do$
DECLARE c record; def text;
BEGIN
    FOR c IN SELECT * FROM (VALUES
        ('calipers_calibrate_text', $q1$format('SELECT array_agg(ctid) FROM (SELECT ctid FROM ONLY %s%s ORDER BY %s OPERATOR(%s) $1::%s LIMIT %s) s',
                    tbl, CASE$q1$, $q1$format('SELECT array_agg(ctid) FILTER (WHERE d <> ''NaN'') FROM (SELECT ctid, (%s OPERATOR(%s) $1::%s)::float8 AS d FROM ONLY %s%s ORDER BY %s OPERATOR(%s) $1::%s LIMIT %s) s',
                    col, op, typ, tbl, CASE$q1$),
        ('calipers_calibrate_text', $q1$    -- (a NULL query is skipped: a distance to NULL orders nothing, so the rows it returns are any)
$q1$, $q1$    -- (a NULL query is skipped, and a zero one under cosine, by the filter above: a distance to it orders nothing, so the rows it returns are any)
$q1$),
        ('calipers_measure_recall', $q1$        CONTINUE WHEN truth IS NULL;
        PERFORM set_config('calipers.recall', target$q1$, $q1$        CONTINUE WHEN truth IS NULL OR dists[1] = 'NaN';  -- (no row, or a zero query under cosine: no row is nearer than another)
        PERFORM set_config('calipers.recall', target$q1$),
        ('calipers_verify', $q1$SELECT ARRAY(SELECT dist FROM i) AS by_index$q1$, $q1$SELECT ARRAY(SELECT dist FROM i WHERE dist <> 'NaN') AS by_index$q1$),
        ('calipers_verify', $q1$(SELECT count(DISTINCT row_id) FROM i) AS distinct_rows$q1$, $q1$(SELECT count(DISTINCT row_id) FROM i WHERE dist <> 'NaN') AS distinct_rows$q1$)
    ) v(name, was, becomes) LOOP
        def := pg_catalog.pg_get_functiondef((SELECT p.oid FROM pg_catalog.pg_proc p WHERE p.proname OPERATOR(pg_catalog.=) c.name::pg_catalog.name
                                              AND p.pronamespace OPERATOR(pg_catalog.=) '@extschema@'::pg_catalog.regnamespace));
        IF pg_catalog.strpos(def, c.was) OPERATOR(pg_catalog.=) 0 THEN
            RAISE EXCEPTION 'pg_calipers: % is not the function of 0.6.0', c.name;
        END IF;
        EXECUTE pg_catalog.replace(def, c.was, c.becomes);
    END LOOP;
END $do$;
