# Copyright 2026 IvorySQL Global Development Team
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('procedures_upgrade');
$node->init;
$node->start;

if ($node->safe_psql('postgres', 'SHOW ivorysql.database_mode') ne 'oracle')
{
	plan skip_all => 'requires an Oracle-mode initdb template';
}

$node->safe_psql('postgres', 'CREATE ROLE proc_upgrade_role NOLOGIN');

my $metadata = q{
SELECT jsonb_build_object(
  'views', (SELECT jsonb_agg(jsonb_build_array(c.oid, c.relname, c.relacl, c.reloptions)
                            ORDER BY c.relname)
            FROM pg_catalog.pg_class c
            WHERE c.oid IN ('sys.all_procedures'::regclass, 'sys.dba_procedures'::regclass)),
  'columns', (SELECT jsonb_agg(jsonb_build_array(a.attrelid, a.attnum, a.attname,
                                                a.atttypid, a.atttypmod, a.attcollation)
                              ORDER BY a.attrelid, a.attnum)
              FROM pg_catalog.pg_attribute a
              WHERE a.attrelid IN ('sys.all_procedures'::regclass, 'sys.dba_procedures'::regclass)
                AND a.attnum > 0 AND NOT a.attisdropped),
  'dependent', 'public.proc_upgrade_dependency'::regclass::oid)::text};

for my $case (
	['byte_pg', 'byte', 'char', 0, 1, 0, 0],
	['char_pg', 'char', 'byte', 0, 0, 0, 0],
	['byte_ora', 'byte', 'byte', 1, 0, 0, 0],
	['fresh_ora', 'byte', 'byte', 1, 0, 0, 1],
	['unexpected', 'byte', 'byte', 0, 0, 1, 0])
{
	my ($db, $initial, $updated, $oracle, $extra, $unexpected, $fresh) = @$case;
	$node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE template0");
	$node->safe_psql($db,
		"DROP EXTENSION ivorysql_ora CASCADE; SET ivorysql.identifier_case_switch=interchange; SET nls_length_semantics='$initial'; CREATE EXTENSION ivorysql_ora VERSION '1.0'",
		connect_to_oraport => 1);

	if (!$fresh)
	{
		# Recreate the 1.0 definitions with the former standalone owner.
		# The first branch has a namespace join only in the fixed definition.
		for my $view ('dba_procedures', 'all_procedures')
		{
			my $definition = $node->safe_psql($db,
				"SET nls_length_semantics='$initial'; SET search_path=pg_catalog; SELECT pg_get_viewdef('sys.$view'::regclass, true)");
			$definition =~ s/^ SELECT sys\.ora_case_trans\(n\.nspname::/ SELECT sys.ora_case_trans(pg_get_userbyid(p.proowner)::/
			  or die "unexpected $view owner expression";
			$definition =~ s/\n\s+JOIN pg_namespace n ON n\.oid = p\.pronamespace//
			  or die "unexpected $view namespace join";
			$node->safe_psql($db,
				"SET nls_length_semantics='$initial'; SET search_path=pg_catalog; CREATE OR REPLACE VIEW sys.$view AS $definition");
		}
	}

	$node->safe_psql($db, q{
CREATE SCHEMA proc_upgrade_owner AUTHORIZATION proc_upgrade_role;
CREATE FUNCTION proc_upgrade_owner.probe() RETURNS integer LANGUAGE sql AS 'SELECT 42';
CREATE FUNCTION proc_upgrade_owner.trigger_func() RETURNS trigger LANGUAGE plpgsql AS
  'BEGIN RETURN NEW; END';
CREATE TABLE proc_upgrade_owner.trigger_table (id integer);
CREATE TRIGGER owner_test_trigger BEFORE INSERT ON proc_upgrade_owner.trigger_table
  FOR EACH ROW EXECUTE FUNCTION proc_upgrade_owner.trigger_func();
GRANT USAGE ON SCHEMA proc_upgrade_owner TO proc_upgrade_role;
GRANT EXECUTE ON FUNCTION proc_upgrade_owner.probe() TO proc_upgrade_role;
GRANT SELECT ON sys.all_procedures, sys.dba_procedures TO proc_upgrade_role;
ALTER VIEW sys.all_procedures SET (security_barrier=true, security_invoker=true);
ALTER VIEW sys.dba_procedures SET (security_barrier=true, security_invoker=true);
CREATE VIEW public.proc_upgrade_dependency AS SELECT owner, object_name FROM sys.all_procedures;
});

	if ($extra)
	{
		$node->safe_psql($db, q{
CREATE TABLE public.proc_upgrade_extra AS SELECT * FROM sys.all_procedures WITH NO DATA;
INSERT INTO public.proc_upgrade_extra(owner, object_name, object_type) VALUES ('EXTRA', 'SENTINEL', 'FUNCTION');
GRANT SELECT ON public.proc_upgrade_extra TO proc_upgrade_role;
});
		my $definition = $node->safe_psql($db,
			"SET nls_length_semantics='$initial'; SET search_path=pg_catalog; SELECT pg_get_viewdef('sys.all_procedures'::regclass,true)");
		$definition =~ s/\s+ORDER BY 1, 4;\s*$// or die 'unexpected ALL_PROCEDURES ordering';
		$node->safe_psql($db,
			"SET nls_length_semantics='$initial'; CREATE OR REPLACE VIEW sys.all_procedures WITH (security_barrier=true, security_invoker=true) AS $definition UNION ALL SELECT * FROM public.proc_upgrade_extra ORDER BY 1, 4");
	}

	if ($unexpected)
	{
		$node->safe_psql($db, q{
CREATE TABLE public.proc_upgrade_archive AS SELECT * FROM sys.all_procedures;
CREATE OR REPLACE VIEW sys.all_procedures WITH (security_barrier=true, security_invoker=true) AS SELECT * FROM public.proc_upgrade_archive;
});
	}

	my $before = $node->safe_psql($db, $metadata);
	my $original_owner = $node->safe_psql($db,
		"SELECT owner FROM sys.dba_procedures WHERE object_name = 'PROBE'");
	my $original_trigger = $node->safe_psql($db,
		"SELECT owner, object_name, object_type FROM sys.dba_procedures WHERE object_name = 'OWNER_TEST_TRIGGER'");
	isnt($original_trigger, '', "$db: trigger fixture is visible");
	my $command = ($oracle ? 'SET ivorysql.identifier_case_switch=interchange; ' : '')
	  . "SET search_path=public,sys,pg_catalog; SET nls_length_semantics='$updated'; ALTER EXTENSION ivorysql_ora UPDATE TO '1.1'; SHOW nls_length_semantics; SHOW ivorysql.compatible_mode; SHOW search_path";
	if ($unexpected)
	{
		my ($stdout, $stderr);
		my $result = $node->psql($db, $command, stdout => \$stdout, stderr => \$stderr);
		isnt($result, 0, "$db: unexpected definition rejects upgrade");
		like($stderr, qr/unexpected definition/, "$db: reports the reason");
		is($node->safe_psql($db, "SELECT extversion FROM pg_extension WHERE extname='ivorysql_ora'"), '1.0', "$db: extension version rolled back");
		is($node->safe_psql($db, $metadata), $before, "$db: view metadata rolled back");
		is($node->safe_psql($db, "SELECT owner FROM sys.dba_procedures WHERE object_name='PROBE'"), $original_owner, "$db: first view rewrite rolled back");
		is($node->safe_psql($db, "SELECT owner, object_name, object_type FROM sys.dba_procedures WHERE object_name='OWNER_TEST_TRIGGER'"), $original_trigger, "$db: trigger row rolled back");
		my $caught = $node->safe_psql($db, q{
SET search_path=public,sys,pg_catalog;
SET nls_length_semantics='byte';
DO $$ BEGIN
  BEGIN
    ALTER EXTENSION ivorysql_ora UPDATE TO '1.1';
    RAISE EXCEPTION 'upgrade unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF position('unexpected definition' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;
END $$;
SHOW nls_length_semantics;
SHOW ivorysql.compatible_mode;
SHOW search_path;
});
		is($caught, "byte\npg\npublic, sys, pg_catalog", "$db: caught failure restores session settings");
		next;
	}

	my $settings = $oracle
	  ? $node->safe_psql($db, $command, connect_to_oraport => 1)
	  : $node->safe_psql($db, $command);
	is($settings, "$updated\n" . ($oracle ? 'oracle' : 'pg') . "\npublic, sys, pg_catalog", "$db: session settings restored");
	is($node->safe_psql($db, $metadata), $before, "$db: view metadata, grants and dependencies preserved");
	for my $view ('all_procedures', 'dba_procedures')
	{
		is($node->safe_psql($db, "SELECT owner FROM sys.$view WHERE object_name='PROBE'"),
			'PROC_UPGRADE_OWNER', "$db: $view reports the routine schema");
		is($node->safe_psql($db, "SELECT owner, object_name, object_type FROM sys.$view WHERE object_name='OWNER_TEST_TRIGGER'"),
			$original_trigger, "$db: $view preserves the trigger row");
	}
	is($node->safe_psql($db, "SET ROLE proc_upgrade_role; SELECT count(*) FROM sys.all_procedures WHERE object_name='OWNER_TEST_TRIGGER'"),
		'1', "$db: permitted role can see trigger");
	$node->safe_psql($db, 'REVOKE EXECUTE ON FUNCTION proc_upgrade_owner.trigger_func() FROM PUBLIC');
	is($node->safe_psql($db, "SET ROLE proc_upgrade_role; SELECT count(*) FROM sys.all_procedures WHERE object_name='OWNER_TEST_TRIGGER'"),
		'0', "$db: trigger still requires function EXECUTE");
	if ($extra)
	{
		is($node->safe_psql($db, "SELECT owner FROM sys.all_procedures WHERE object_name='SENTINEL'"),
			'EXTRA', "$db: extra UNION branch preserved");
	}
}

done_testing();
