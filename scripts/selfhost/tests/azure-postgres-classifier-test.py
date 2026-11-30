#!/usr/bin/env python3
"""Emit real-Postgres, transaction-rolled-back tests of the actual pre SQL.

Run only on a disposable superuser test database, with no existing pipeline
roles: python3 this-file.py | psql -X -v ON_ERROR_STOP=1 test_database
No cloud connection or credential acquisition exists in this test.
"""
from pathlib import Path
import re

source = (Path(__file__).resolve().parents[3] / 'docs/azure-install/postgres-setup.sh').read_text()
match = re.search(r'legacy_role="\$\(query_su hoopdb "(select 1 from pg_authid r\n.*?)"\)"', source, re.S)
assert match, 'actual legacy role query not found'
query = match.group(1)
assert 'limit 1' in query and ';' not in query
baseline = """CREATE ROLE session_directory_search_worker NOLOGIN NOINHERIT NOBYPASSRLS NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
ALTER ROLE session_directory_search_worker SET statement_timeout='2s';"""
cases = [('empty fresh graph', '', False), ('exact CNPG baseline', baseline, False)]
for role in ('hoopdb_owner', 'sessions_pipeline_runtime', 'search_consumer_runtime'):
    cases.append(('genuine role '+role, 'CREATE ROLE '+role+';', True))
for attr in ('LOGIN','INHERIT','BYPASSRLS','SUPERUSER','CREATEDB','CREATEROLE','REPLICATION', 'CONNECTION LIMIT 1', "VALID UNTIL '2099-01-01'", "PASSWORD 'synthetic-test-only'"):
    cases.append(('changed '+attr.split()[0], baseline+'\nALTER ROLE session_directory_search_worker '+attr+';', True))
for label, mutation in [
    ('missing timeout', 'ALTER ROLE session_directory_search_worker RESET ALL;'),
    ('different timeout', "ALTER ROLE session_directory_search_worker SET statement_timeout='3s';"),
    ('additional setting', "ALTER ROLE session_directory_search_worker SET lock_timeout='1s';"),
    ('database setting', "ALTER ROLE session_directory_search_worker IN DATABASE postgres SET statement_timeout='2s';"),
    ('membership outgoing', 'CREATE ROLE probe_parent; GRANT probe_parent TO session_directory_search_worker;'),
    ('membership incoming', 'CREATE ROLE probe_member; GRANT session_directory_search_worker TO probe_member;'),
    ('schema ownership', 'CREATE SCHEMA probe_owned AUTHORIZATION session_directory_search_worker;'),
    ('object grant', 'CREATE TABLE probe_grant(id integer); GRANT SELECT ON probe_grant TO session_directory_search_worker;'),
]: cases.append((label, baseline+'\n'+mutation, True))
print('\\set ON_ERROR_STOP on')
for index,(label,setup,expected) in enumerate(cases,1):
    print('BEGIN;\n'+setup)
    print("DO $assert$ BEGIN IF EXISTS ("+query+") IS DISTINCT FROM "+str(expected).lower()+" THEN RAISE EXCEPTION 'classifier case % failed', "+str(index)+"; END IF; END $assert$;")
    print('ROLLBACK;\n\\echo ok '+str(index)+' - '+label)
# A genuine sessions schema remains a legacy hold even with the inert role.
assert '[[ -n "$legacy_schema" || -n "$legacy_role" ]]' in source
print('BEGIN;\n'+baseline+'\nCREATE SCHEMA sessions;')
print("DO $assert$ BEGIN IF NOT (to_regnamespace('sessions') IS NOT NULL OR EXISTS ("+query+")) THEN RAISE EXCEPTION 'existing sessions schema lost legacy hold'; END IF; END $assert$;")
print('ROLLBACK;\n\\echo ok '+str(len(cases)+1)+' - sessions schema retains legacy hold')
