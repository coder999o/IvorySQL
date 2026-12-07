--
-- ora_ascii.sql: test ASCII function
--
--
select ascii(321) from dual;

select ascii(213.3f) from dual;

select ascii(123.4d) from dual;

select ascii('abc') from dual;

select ascii('xyz') from dual;

select ascii(to_char('2026-01-01'::date,'DD-MON-YYYY HH24:MI:SS')) from dual;

select ascii(to_char('2026-01-11 01:02:03.00'::timestamp,'DD-MON-YYYY HH24:MI:SS.FF6')) from dual;

select ascii(to_char('2026-01-22 01:02:03.00 +01:00'::timestamptz,'DD-MON-YYYY HH24:MI:SS TZH:TZM')) from dual;

select ascii('') is null from dual;

-- VARCHAR2 BYTE uses the full database-encoding value of the first character.
select ascii(v), sys.ascii(v), pg_typeof(sys.ascii(v))
from (select 'A'::varchar2(10 byte) v) s;
select ascii(v), sys.ascii(v)
from (select 'Á'::varchar2(10 byte) v) s;
select ascii(v), sys.ascii(v)
from (select '€'::varchar2(10 byte) v) s;
select ascii(v), sys.ascii(v)
from (select '😂'::varchar2(10 byte) v) s;
select sys.ascii('😂A'::varchar2(10 byte)),
       sys.ascii(NULL::varchar2(10 byte)),
       sys.ascii(''::varchar2(10 byte));
