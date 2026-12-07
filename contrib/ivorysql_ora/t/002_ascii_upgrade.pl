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

my $node = PostgreSQL::Test::Cluster->new('ascii_upgrade');
$node->init;
$node->start;

for my $db ('ascii_upgrade', 'ascii_conflict')
{
	$node->safe_psql('postgres',
		"CREATE DATABASE $db TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");
	$node->safe_psql($db, q{
		DROP EXTENSION ivorysql_ora CASCADE;
		SET ivorysql.identifier_case_switch = interchange;
		CREATE EXTENSION ivorysql_ora VERSION '1.0';
	}, connect_to_oraport => 1);
}

my $old_oid = $node->safe_psql('ascii_upgrade', q{
	SELECT 'sys.ascii(sys.oravarcharchar)'::regprocedure::oid;
});
$node->safe_psql('ascii_upgrade', q{
	CREATE VIEW public.ascii_existing AS
		SELECT sys.ascii('A'::sys.oravarcharchar) AS result;
	CREATE VIEW public.ascii_byte_existing AS
		SELECT ascii('😂'::varchar2(10 byte)) AS result;
	REVOKE EXECUTE ON FUNCTION sys.ascii(sys.oravarcharchar) FROM PUBLIC;
}, connect_to_oraport => 1);
my $old_byte_value = $node->safe_psql('ascii_upgrade', q{
	SELECT result FROM public.ascii_byte_existing;
});
is($old_byte_value, '128514', 'old BYTE view uses the pre-upgrade resolution');
$node->safe_psql('ascii_upgrade', q{
	SET ivorysql.identifier_case_switch = interchange;
	ALTER EXTENSION ivorysql_ora UPDATE TO '1.1';
}, connect_to_oraport => 1);

is($node->safe_psql('ascii_upgrade', q{
	SELECT 'sys.ascii(sys.oravarcharchar)'::regprocedure::oid;
}), $old_oid, 'upgrade preserves existing character overload OID');
is($node->safe_psql('ascii_upgrade', q{
	SELECT result FROM public.ascii_existing;
}), '65', 'upgrade preserves dependent view');
is($node->safe_psql('ascii_upgrade', q{
	SELECT result FROM public.ascii_byte_existing;
}), $old_byte_value, 'upgrade preserves previously bound BYTE view');
is($node->safe_psql('ascii_upgrade', q{
	SELECT coalesce(bool_or(a.grantee = 0 AND a.privilege_type = 'EXECUTE'), false)
	FROM pg_proc p CROSS JOIN LATERAL
		aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
	WHERE p.oid = 'sys.ascii(sys.oravarcharchar)'::regprocedure;
}), 'f', 'upgrade preserves existing function privileges');
is($node->safe_psql('ascii_upgrade', q{
	SELECT sys.ascii(convert_from(decode('f09f9882', 'hex'), 'UTF8')::sys.oravarcharbyte),
		pg_typeof(sys.ascii('A'::sys.oravarcharbyte)) = 'sys.number'::regtype;
}), '4036991106|t', 'upgraded BYTE overload returns the full value');
is($node->safe_psql('ascii_upgrade', q{
	SELECT count(*) FROM pg_depend d
	JOIN pg_extension e ON e.oid = d.refobjid
	WHERE d.classid = 'pg_proc'::regclass AND d.refclassid = 'pg_extension'::regclass
		AND d.objid = 'sys.ascii(sys.oravarcharbyte)'::regprocedure
		AND d.deptype = 'e' AND e.extname = 'ivorysql_ora';
}), '1', 'new overload belongs to the extension');
is($node->safe_psql('ascii_upgrade', q{
	SELECT pg_catalog.ascii('é'::text), ascii('é'::text);
}), '233|233', 'PostgreSQL text calls retain their behavior');

$node->safe_psql('ascii_conflict', q{
	CREATE FUNCTION sys.ascii(sys.oravarcharbyte) RETURNS integer
	LANGUAGE SQL IMMUTABLE AS 'SELECT 42';
}, connect_to_oraport => 1);
my ($status, $stdout, $stderr) = $node->psql('ascii_conflict', q{
	SET ivorysql.identifier_case_switch = interchange;
	ALTER EXTENSION ivorysql_ora UPDATE TO '1.1';
}, connect_to_oraport => 1);
isnt($status, 0, 'upgrade rejects a conflicting user function');
like($stderr, qr/already exists/, 'conflict identifies the existing function');
is($node->safe_psql('ascii_conflict', q{
	SELECT extversion FROM pg_extension WHERE extname = 'ivorysql_ora';
}), '1.0', 'failed upgrade retains the old extension version');
is($node->safe_psql('ascii_conflict', q{
	SELECT sys.ascii('A'::sys.oravarcharbyte);
}), '42', 'failed upgrade retains the user function');

$node->safe_psql('postgres', q{
	CREATE DATABASE ascii_latin TEMPLATE template0 ENCODING 'LATIN1' LOCALE 'C';
});
$node->safe_psql('ascii_latin', q{
	DROP EXTENSION ivorysql_ora CASCADE;
	SET ivorysql.identifier_case_switch = interchange;
	CREATE EXTENSION ivorysql_ora;
}, connect_to_oraport => 1);
is($node->safe_psql('ascii_latin', q{
	SELECT current_setting('server_encoding'), sys.ascii(chr(233)::sys.oravarcharbyte);
}), 'LATIN1|233', 'single-byte database returns its character encoding value');

$node->stop;
done_testing();
