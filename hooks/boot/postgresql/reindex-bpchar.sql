-- PostgreSQL 14.25, 15.20, 16.16, 17.12, and 18.7 disabled deduplication for these operator
-- classes. Existing indexes can retain an obsolete allequalimage flag.
-- Select all key positions, including expression and multicolumn indexes.
SELECT pg_catalog.format('REINDEX INDEX %I.%I', n.nspname, c.relname)
FROM pg_catalog.pg_index AS i
JOIN pg_catalog.pg_class AS c ON c.oid = i.indexrelid
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
JOIN pg_catalog.pg_am AS am ON am.oid = c.relam
WHERE i.indisvalid AND c.relkind = 'i' AND c.relpersistence != 't'
  AND am.amname = 'btree'
  -- INCLUDE indexes cannot use deduplication.
  AND i.indnatts = i.indnkeyatts
  AND EXISTS (
    SELECT 1 FROM pg_catalog.pg_opclass AS opc
    WHERE opc.oid = ANY(i.indclass)
      AND opc.opcnamespace = 'pg_catalog'::pg_catalog.regnamespace
      AND opc.opcname IN ('bpchar_ops', 'bpchar_pattern_ops')
  )
ORDER BY n.nspname, c.relname;
