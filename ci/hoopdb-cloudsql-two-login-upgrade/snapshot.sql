-- Normalized catalog snapshot of ONE login (psql variable :role), for an exact
-- comparison with expected/<role>.json. Run by the fixture superuser in the
-- HoopDb database. No password material: pg_roles masks rolpassword and the
-- column is never selected; no OIDs (they differ per cluster), names only.
--
-- Privileges are EFFECTIVE (has_*_privilege), so rights that come only from
-- PUBLIC are included; explicit_grants lists only the ACL entries that name the
-- role itself, so the difference shows what is PUBLIC-derived. Objects that
-- belong to an extension are summarized by count, not listed.
\set ON_ERROR_STOP 1
WITH r AS (
  SELECT * FROM pg_roles WHERE rolname = :'role'
), app_ns AS (
  SELECT n.oid, n.nspname FROM pg_namespace n
   WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
     AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp%'
), ext_member AS (
  SELECT classid, objid FROM pg_depend WHERE deptype = 'e'
), rels AS (
  SELECT c.oid, c.relkind, quote_ident(n.nspname) || '.' || quote_ident(c.relname) AS name
    FROM pg_class c JOIN app_ns n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
     AND NOT EXISTS (SELECT 1 FROM ext_member e WHERE e.classid = 'pg_class'::regclass AND e.objid = c.oid)
), procs AS (
  SELECT p.oid, p.oid::regprocedure::text AS name, p.prosecdef,
         EXISTS (SELECT 1 FROM ext_member e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid) AS ext
    FROM pg_proc p JOIN app_ns n ON n.oid = p.pronamespace
), tpriv(p) AS (
  VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')
), cpriv(p) AS (
  VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('REFERENCES')
), spriv(p) AS (
  VALUES ('USAGE'), ('SELECT'), ('UPDATE')
)
SELECT jsonb_build_object(
  'role', r.rolname,
  'attributes', jsonb_build_object(
    'login', r.rolcanlogin, 'inherit', r.rolinherit, 'superuser', r.rolsuper,
    'createrole', r.rolcreaterole, 'createdb', r.rolcreatedb,
    'replication', r.rolreplication, 'bypassrls', r.rolbypassrls,
    'connlimit', r.rolconnlimit, 'valid_until', r.rolvaliduntil),
  -- Role-wide ("*") and per-database settings, each config sorted.
  'settings', (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'database', coalesce(d.datname, '*'),
        'config', (SELECT jsonb_agg(c ORDER BY c) FROM unnest(s.setconfig) c))
      ORDER BY coalesce(d.datname, '*')), '[]')
     FROM pg_db_role_setting s LEFT JOIN pg_database d ON d.oid = s.setdatabase
    WHERE s.setrole = r.oid),
  'member_of', (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'role', g.rolname, 'grantor', gr.rolname, 'admin_option', m.admin_option,
        'inherit_option', m.inherit_option, 'set_option', m.set_option)
      ORDER BY g.rolname, gr.rolname), '[]')
     FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid JOIN pg_roles gr ON gr.oid = m.grantor
    WHERE m.member = r.oid),
  'members', (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'member', u.rolname, 'grantor', gr.rolname, 'admin_option', m.admin_option,
        'inherit_option', m.inherit_option, 'set_option', m.set_option)
      ORDER BY u.rolname, gr.rolname), '[]')
     FROM pg_auth_members m JOIN pg_roles u ON u.oid = m.member JOIN pg_roles gr ON gr.oid = m.grantor
    WHERE m.roleid = r.oid),
  'owns', jsonb_build_object(
    'databases', (SELECT count(*) FROM pg_database WHERE datdba = r.oid),
    'schemas', (SELECT count(*) FROM pg_namespace WHERE nspowner = r.oid),
    'relations', (SELECT count(*) FROM pg_class WHERE relowner = r.oid),
    'functions', (SELECT count(*) FROM pg_proc WHERE proowner = r.oid)),
  'default_acl_entries', (SELECT count(*) FROM pg_default_acl a, aclexplode(a.defaclacl) x
    WHERE x.grantee = r.oid),
  'databases', (SELECT jsonb_agg(jsonb_build_object(
        'database', d.datname,
        'privileges', (SELECT coalesce(jsonb_agg(p ORDER BY p), '[]') FROM unnest(ARRAY['CONNECT', 'CREATE', 'TEMPORARY']) p
                        WHERE has_database_privilege(r.oid, d.oid, p)),
        'grantable', (SELECT coalesce(jsonb_agg(p ORDER BY p), '[]') FROM unnest(ARRAY['CONNECT', 'CREATE', 'TEMPORARY']) p
                        WHERE has_database_privilege(r.oid, d.oid, p || ' WITH GRANT OPTION')))
      ORDER BY d.datname)
     FROM pg_database d WHERE d.datallowconn),
  'schemas', (SELECT coalesce(jsonb_agg(jsonb_build_object('schema', n.nspname, 'privileges', x.privs) ORDER BY n.nspname), '[]')
     FROM app_ns n,
     LATERAL (SELECT jsonb_agg(p ORDER BY p) AS privs FROM unnest(ARRAY['USAGE', 'CREATE']) p
               WHERE has_schema_privilege(r.oid, n.oid, p)) x
    WHERE x.privs IS NOT NULL),
  'relations', (SELECT coalesce(jsonb_agg(jsonb_build_object('relation', t.name) || t.detail ORDER BY t.name), '[]') FROM (
     SELECT rel.name, jsonb_strip_nulls(jsonb_build_object(
       'table', (SELECT jsonb_agg(p ORDER BY p) FROM tpriv WHERE rel.relkind <> 'S' AND has_table_privilege(r.oid, rel.oid, p)),
       'table_grantable', (SELECT jsonb_agg(p ORDER BY p) FROM tpriv WHERE rel.relkind <> 'S' AND has_table_privilege(r.oid, rel.oid, p || ' WITH GRANT OPTION')),
       'sequence', (SELECT jsonb_agg(p ORDER BY p) FROM spriv WHERE rel.relkind = 'S' AND has_sequence_privilege(r.oid, rel.oid, p)),
       'columns', (SELECT jsonb_object_agg(cp.p, cp.cols) FROM (
          SELECT cpriv.p, jsonb_agg(a.attname ORDER BY a.attname) AS cols
            FROM cpriv, pg_attribute a
           WHERE rel.relkind <> 'S' AND a.attrelid = rel.oid AND a.attnum > 0 AND NOT a.attisdropped
             AND has_column_privilege(r.oid, rel.oid, a.attnum, cpriv.p)
             AND NOT has_table_privilege(r.oid, rel.oid, cpriv.p)
           GROUP BY cpriv.p) cp),
       'columns_grantable', (SELECT jsonb_agg(DISTINCT a.attname) FROM cpriv, pg_attribute a
           WHERE rel.relkind <> 'S' AND a.attrelid = rel.oid AND a.attnum > 0 AND NOT a.attisdropped
             AND has_column_privilege(r.oid, rel.oid, a.attnum, cpriv.p || ' WITH GRANT OPTION'))
     )) AS detail
       FROM rels rel) t
    WHERE t.detail <> '{}'::jsonb),
  -- Every non-extension function the login may EXECUTE (explicit or PUBLIC-derived).
  'functions_execute', (SELECT coalesce(jsonb_agg(jsonb_build_object('function', f.name, 'security_definer', f.prosecdef) ORDER BY f.name), '[]')
     FROM procs f WHERE NOT f.ext AND has_function_privilege(r.oid, f.oid, 'EXECUTE')),
  'functions_execute_grantable', (SELECT coalesce(jsonb_agg(f.name ORDER BY f.name), '[]')
     FROM procs f WHERE has_function_privilege(r.oid, f.oid, 'EXECUTE WITH GRANT OPTION')),
  -- Extension functions (pg_trgm, btree_gin, plpgsql): PUBLIC EXECUTE by default.
  'extension_functions_execute', (SELECT count(*) FROM procs f WHERE f.ext AND has_function_privilege(r.oid, f.oid, 'EXECUTE')),
  -- ACL entries that name this role directly (not PUBLIC), with grant option.
  'explicit_grants', (SELECT coalesce(jsonb_agg(g ORDER BY g->>'object', g->>'privilege'), '[]') FROM (
       SELECT jsonb_build_object('object', 'database ' || d.datname, 'privilege', x.privilege_type, 'grantable', x.is_grantable) AS g
         FROM pg_database d, aclexplode(d.datacl) x WHERE x.grantee = r.oid
       UNION ALL
       SELECT jsonb_build_object('object', 'schema ' || n.nspname, 'privilege', x.privilege_type, 'grantable', x.is_grantable)
         FROM pg_namespace n, aclexplode(n.nspacl) x WHERE x.grantee = r.oid
       UNION ALL
       SELECT jsonb_build_object('object', 'relation ' || rel.name, 'privilege', x.privilege_type, 'grantable', x.is_grantable)
         FROM rels rel JOIN pg_class c ON c.oid = rel.oid, aclexplode(c.relacl) x WHERE x.grantee = r.oid
       UNION ALL
       SELECT jsonb_build_object('object', 'column ' || rel.name || '.' || a.attname, 'privilege', x.privilege_type, 'grantable', x.is_grantable)
         FROM rels rel JOIN pg_attribute a ON a.attrelid = rel.oid, aclexplode(a.attacl) x WHERE x.grantee = r.oid
       UNION ALL
       SELECT jsonb_build_object('object', 'function ' || f.name, 'privilege', x.privilege_type, 'grantable', x.is_grantable)
         FROM procs f JOIN pg_proc p ON p.oid = f.oid, aclexplode(p.proacl) x WHERE x.grantee = r.oid
     ) e),
  -- Row security that applies to this login (named, or PUBLIC) on relations it can read.
  'policies', (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'relation', rel.name, 'policy', pol.polname, 'command', pol.polcmd, 'permissive', pol.polpermissive,
        'to_public', 0 = ANY(pol.polroles),
        'using', pg_get_expr(pol.polqual, pol.polrelid), 'with_check', pg_get_expr(pol.polwithcheck, pol.polrelid))
      ORDER BY rel.name, pol.polname), '[]')
     FROM pg_policy pol JOIN rels rel ON rel.oid = pol.polrelid
    WHERE (r.oid = ANY(pol.polroles) OR 0 = ANY(pol.polroles))
      AND has_any_column_privilege(r.oid, rel.oid, 'SELECT')),
  'row_security', (SELECT coalesce(jsonb_agg(jsonb_build_object('relation', rel.name, 'enabled', c.relrowsecurity, 'forced', c.relforcerowsecurity) ORDER BY rel.name), '[]')
     FROM rels rel JOIN pg_class c ON c.oid = rel.oid
    WHERE rel.relkind <> 'S' AND has_any_column_privilege(r.oid, rel.oid, 'SELECT'))
)::text
FROM r;
