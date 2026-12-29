#!/usr/bin/env bash
# sql-spider end-to-end regression tests.
#
# Each test drives the REAL CLI (dotnet run) against a small fixture corpus and asserts on the
# observable outputs: node/edge counts, frontier contents, closure verdict, exit codes, and the
# absorb round-trip. Most fixtures encode a specific bug that has been fixed; if one of these
# fails, that bug is back.
#
# usage:  bash tests/run-tests.sh        (from the repo root or anywhere)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN() { dotnet run -c Release --project "$ROOT" -- "$@"; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok    - $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL  - $1"; }
check() { # check <description> <haystack> <needle>
  case "$2" in *"$3"*) ok "$1";; *) fail "$1 (wanted: $3)";; esac
}

echo "== build once =="
dotnet build "$ROOT" -c Release -v q -nologo >/dev/null || { echo "BUILD FAILED"; exit 1; }

echo "== shipped examples close with the documented numbers =="
out=$(RUN extract "$ROOT/examples/northwind" "$WORK/nw.json" "$WORK/nwf.json" 2>&1)
check "northwind: 36 nodes / 66 edges" "$out" "nodes:36 edges:66"
check "northwind: closure holds" "$out" "OK: single connected component"
out=$(RUN extract "$ROOT/examples/sqlite" "$WORK/ch.json" "$WORK/chf.json" --dialect sqlite 2>&1)
check "chinook (sqlite): 11 nodes / 10 edges" "$out" "nodes:11 edges:10"
check "chinook: closure holds" "$out" "OK: single connected component"
out=$(RUN extract "$ROOT/examples/adventureworks/step3-closed" "$WORK/aw.json" "$WORK/awf.json" 2>&1)
check "adventureworks step3: closure holds" "$out" "OK: single connected component"
check "adventureworks step3: frontier empty" "$out" "FRONTIER: 0 undefined procs, 0 undefined tables"

echo "== t-sql extraction =="
mkdir -p "$WORK/coa"
printf 'create table dbo.t (id int);\ngo\ncreate or alter procedure dbo.p as select * from dbo.t;\n' > "$WORK/coa/x.sql"
out=$(RUN extract "$WORK/coa" 2>&1)
check "create-or-alter objects register (2 nodes, 1 edge)" "$out" "nodes:2 edges:1"

mkdir -p "$WORK/fn"
printf 'create procedure dbo.p as select dbo.fn_missing(1);\n' > "$WORK/fn/p.sql"
out=$(RUN extract "$WORK/fn" "$WORK/fn/g.json" "$WORK/fn/f.json" 2>&1)
check "undefined function reaches the frontier" "$out" "FRONTIER: 1 undefined procs"
check "frontier names the function" "$(cat "$WORK/fn/f.json")" "fn_missing"

mkdir -p "$WORK/trg"
printf 'create table dbo.orders (id int);\ngo\ncreate table dbo.audit_log (id int);\ngo\ncreate trigger trg on dbo.orders after insert as insert into dbo.audit_log select 1;\n' > "$WORK/trg/x.sql"
out=$(RUN extract "$WORK/trg" 2>&1)
check "trigger connects to its ON table (closed, 3 edges)" "$out" "nodes:3 edges:3"
check "trigger corpus closes" "$out" "OK: single connected component"

mkdir -p "$WORK/wr"
printf 'create procedure dbo.p as begin select id into dbo.archive_new from dbo.src; truncate table dbo.archive; merge dbo.dim as d using dbo.stg as s on d.id=s.id when matched then update set d.x=s.x; end\n' > "$WORK/wr/p.sql"
out=$(RUN extract "$WORK/wr" "$WORK/wr/g.json" "$WORK/wr/f.json" 2>&1)
check "select-into / truncate / merge targets captured (5 frontier tables)" "$out" "5 undefined tables"

mkdir -p "$WORK/insexec"
printf 'create procedure dbo.p as begin insert into #t_rates exec dbo.get_rates @a, @b; end\n' > "$WORK/insexec/p.sql"
out=$(RUN extract "$WORK/insexec" "$WORK/insexec/g.json" "$WORK/insexec/f.json" 2>&1)
check "INSERT...EXEC emits a calls edge (frontier has the proc)" "$out" "FRONTIER: 1 undefined procs"
check "frontier names the exec'd proc" "$(cat "$WORK/insexec/f.json")" "get_rates"

mkdir -p "$WORK/meth"
printf 'create table dbo.emp (node hierarchyid);\ngo\ncreate procedure dbo.p as select node.GetLevel() from dbo.emp;\n' > "$WORK/meth/x.sql"
out=$(RUN extract "$WORK/meth" "$WORK/meth/g.json" "$WORK/meth/f.json" 2>&1)
check "hierarchyid method is not a phantom function" "$out" "FRONTIER: 0 undefined procs"

echo "== sqlite extraction =="
mkdir -p "$WORK/strg"
printf 'CREATE TABLE c (id INTEGER PRIMARY KEY, x TEXT);\nCREATE TABLE log_a (id INTEGER);\nCREATE TRIGGER trg_c BEFORE UPDATE ON c BEGIN INSERT INTO log_a VALUES (1); END;\n' > "$WORK/strg/s.sql"
out=$(RUN extract "$WORK/strg" --dialect sqlite 2>&1)
check "UPDATE trigger: no phantom 'on' table" "$out" "FRONTIER: 0 undefined procs, 0 undefined tables"
check "UPDATE trigger corpus closes" "$out" "OK: single connected component"

mkdir -p "$WORK/strg2"
printf 'CREATE TABLE t (id INTEGER);\nCREATE TABLE log_a (id INTEGER);\nCREATE TABLE log_b (id INTEGER);\nCREATE TRIGGER trg_t AFTER INSERT ON t BEGIN INSERT INTO log_a VALUES (1); INSERT INTO log_b VALUES (2); END;\n' > "$WORK/strg2/s.sql"
out=$(RUN extract "$WORK/strg2" --dialect sqlite 2>&1)
check "multi-statement trigger keeps every edge (closed, 4 nodes)" "$out" "nodes:4 edges:3"
check "multi-statement trigger corpus closes" "$out" "OK: single connected component"

echo "== absorb round-trip =="
mkdir -p "$WORK/ab/corpus" "$WORK/ab/stage"
printf 'create table dbo.orderhdr (id int, custid int);\n' > "$WORK/ab/corpus/orderhdr.sql"
printf 'table_name,column_name,ordinal,data_type,max_length,is_nullable\ncustomer,id,1,int,,NO\ncustomer,note,2,nvarchar,-1,YES\ncustomer,order,3,varchar,10,YES\n' > "$WORK/ab/stage/schema.csv"
printf 'fk_table,fk_column,pk_table,pk_column\norderhdr,custid,customer,id\n' > "$WORK/ab/stage/fk.csv"
RUN absorb "$WORK/ab/stage/schema.csv" "$WORK/ab/stage/fk.csv" --corpus "$WORK/ab/corpus" >/dev/null 2>&1
synth=$(cat "$WORK/ab/corpus/customer.sql" 2>/dev/null || echo MISSING)
check "varchar(max) synthesized (not -1)" "$synth" "nvarchar(max)"
check "reserved-word column bracketed" "$synth" "[order]"
check "fk materialized as alter-table DDL" "$(cat "$WORK/ab/corpus/"*.sql)" "add foreign key"
out=$(RUN extract "$WORK/ab/corpus" 2>&1)
check "fk round-trip closes the ring" "$out" "OK: single connected component"
check "fk round-trip leaves no frontier" "$out" "FRONTIER: 0 undefined procs, 0 undefined tables"

echo "== absorb and flag hardening =="
mkdir -p "$WORK/glob/corpus" "$WORK/glob/stage"
printf 'object_name,object_type,d00\nmyproc,P,create procedure myproc as select 1\n' > "$WORK/glob/stage/defs.csv"
RUN absorb "$WORK/glob/stage/*.csv" --corpus "$WORK/glob/corpus" >/dev/null 2>&1   # QUOTED glob = literal arg, like windows
[ -f "$WORK/glob/corpus/myproc.sql" ] && ok "literal glob arg expands in-process (windows path)" || fail "literal glob arg expands in-process"
RUN absorb "$WORK/glob/stage/*.nope" --corpus "$WORK/glob/corpus" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && ok "zero-absorb exits nonzero" || fail "zero-absorb exits nonzero (got $rc)"
mkdir -p "$WORK/gfeq"
printf 'create table t (id int);\n' > "$WORK/gfeq/t.sql"
RUN extract "$WORK/gfeq" "$WORK/gfeq/g.json" "$WORK/gfeq/f.json" --graphify=$WORK/gfeq/gf.json >/dev/null 2>&1
[ -f "$WORK/gfeq/gf.json" ] && [ -f "$WORK/gfeq/g.json" ] && ok "--graphify=path writes both files, eats no positionals" || fail "--graphify=path form"

echo "== guards and exit codes =="
mkdir -p "$WORK/empty"
out=$(RUN extract "$WORK/empty" 2>&1); rc=$?
check "empty corpus errors loudly" "$out" "no .sql files"
[ $rc -ne 0 ] && ok "empty corpus exits nonzero" || fail "empty corpus exits nonzero"
mkdir -p "$WORK/disc"
printf 'create table a (id int);\n' > "$WORK/disc/a.sql"
printf 'create table b (id int);\n' > "$WORK/disc/b.sql"
RUN round "$WORK/disc" >/dev/null 2>&1; rc=$?
[ $rc -eq 2 ] && ok "round surfaces the audit verdict on the final round (exit 2)" || fail "round surfaces the audit verdict on the final round (got exit $rc)"

echo "== reverse =="
mkdir -p "$WORK/rev"
printf 'referencing,referenced\nsomeproc,myroot     \n' > "$WORK/rev/refs.csv"
out=$(RUN reverse "$WORK/rev/refs.csv" "$WORK/rev/out" --roots myroot 2>&1)
check "right-padded referenced values still match roots" "$out" "1 objects referencing myroot"

echo "== first use: seed one table, round until closed =="
# the documented first use, command for command: seed -> run the queries -> absorb -> round ->
# run the staged queries -> absorb -> round ... until round says there is nothing left to pull.
# fake_db stands in for the database. it answers each emitted query from the catalog files in
# tests/fixtures/shop, the way the catalog views would, and reads the names out of the query's
# own in (...) list, so it only ever returns what the query asked for. like the real column
# catalog, it returns the columns of VIEWS as well as tables.
#
# the shop: orders -> customers; order_items -> orders, products; products -> suppliers;
# a view, a trigger and a proc that reference orders; that proc reads a second view and calls a
# second proc. NOT part of the closure around orders: stock (a key to products, not to orders),
# warehouses, usp_restock.
fake_db() { # fake_db <fixture-dir> <query.sql>   -> csv on stdout
  local fx="$1" q="$2" names file col
  names=$(grep " in (" "$q" | head -1 | grep -o "'[^']*'" | tr -d "'" | paste -sd'|' -)
  if   grep -q "sys.sql_modules" "$q"; then file=modules.csv; col=1
  elif grep -q "information_schema.columns" "$q"; then file=columns.csv; col=1
  elif grep -q "sys.sql_expression_dependencies" "$q"; then file=deps.csv; col=3
  elif grep -q "sys.foreign_keys" "$q"; then
    file=fks.csv; col=1
    if grep -q "or tr.name in" "$q"; then col="1,3"; fi
  else echo "fake_db: unknown query $q" >&2; return 1
  fi
  awk -F, -v names="|$names|" -v cols="$col" '
    NR == 1 { print; next }
    { n = split(cols, c, ","); for (i = 1; i <= n; i++) if (index(names, "|" $c[i] "|")) { print; next } }
  ' "$fx/$file"
}
answer() { for q in "$1"/*.sql; do fake_db "$ROOT/tests/fixtures/shop" "$q" > "${q%.sql}.csv"; done; }

SHOP="$WORK/shop"; mkdir -p "$SHOP"
RUN seed Orders "$SHOP/stage" >/dev/null 2>&1
answer "$SHOP/stage"
RUN absorb "$SHOP"/stage/*.csv --corpus "$SHOP/corpus" >/dev/null 2>&1
rounds=0; rc=1; out=""
while [ $rounds -lt 8 ]; do
  rounds=$((rounds+1))
  out=$(RUN round "$SHOP/corpus" 2>&1); rc=$?
  case "$out" in *"frontier is EMPTY"*) break;; esac
  pat=$(printf '%s\n' "$out" | sed -n 's/.*sql-spider absorb \(.*\) --corpus.*/\1/p' | tail -1)   # the batch this round printed
  for q in ${pat%.csv}.sql; do fake_db "$ROOT/tests/fixtures/shop" "$q" > "${q%.sql}.csv"; done
  RUN absorb "$pat" --corpus "$SHOP/corpus" >/dev/null 2>&1
done
defined=$(sed -n '/"defined": \[/,/\]/p' "$SHOP/corpus/frontier.json" 2>/dev/null | grep -o '"[a-z_]*"' | tr -d '"' | grep -v '^defined$' | LC_ALL=C sort | paste -sd' ' -)
want="audit_log customers order_items orders products suppliers trg_orders_ins usp_log usp_ship_order v_customer_names v_order_totals"
[ "$defined" = "$want" ] && ok "seed + rounds pull the whole closure around the seed (11 objects)" || fail "seed + rounds pull the whole closure (got: $defined)"
check "the last round reports closure" "$out" "OK: single connected component"
[ $rc -eq 0 ] && ok "the last round exits 0" || fail "the last round exits 0 (got $rc after $rounds rounds)"
graph=$(cat "$SHOP/corpus/graph.json" 2>/dev/null)
check "a table that points at the seed by foreign key is pulled and linked" "$graph" '"source":"order_items","target":"orders","relation":"fk"'
check "the seed's own foreign key is pulled" "$graph" '"source":"orders","target":"customers","relation":"fk"'
check "a referenced view arrives as a view, not a synthesized table" "$graph" '"source_file":"v_customer_names.sql","metadata":{"language":"sql","kind":"view"'
check "the view keeps what it reads" "$graph" '"source":"v_customer_names","target":"customers","relation":"references"'

echo "== the closure verdict =="
out=$(RUN extract "$ROOT/examples/adventureworks/step1-seed" "$WORK/aw1.json" "$WORK/aw1f.json" 2>&1); rc=$?
check "a connected graph with 7 undefined tables is not closed" "$out" "FAIL: closure is NOT complete"
[ $rc -eq 2 ] && ok "an unclosed frontier exits 2" || fail "an unclosed frontier exits 2 (got $rc)"
check "frontier.json agrees (closed: false)" "$(cat "$WORK/aw1f.json")" '"closed": false'
mkdir -p "$WORK/pf"
printf 'create table dbo.a (id int);\ngo\ncreate procedure dbo.p as select * frm dbo.a a a a;\n' > "$WORK/pf/x.sql"
printf 'create view dbo.v as select * from dbo.a;\n' > "$WORK/pf/v.sql"
out=$(RUN extract "$WORK/pf" "$WORK/pf/g.json" "$WORK/pf/f.json" 2>&1); rc=$?
check "a file that does not parse fails the closure" "$out" "parse failed: 1 file: x.sql"
[ $rc -eq 2 ] && ok "a parse failure exits 2" || fail "a parse failure exits 2 (got $rc)"

echo "== views are not tables =="
mkdir -p "$WORK/vw/stage"
printf 'object_name,object_type,d00\nv_names,VIEW,"create view dbo.v_names as select c.id from dbo.customers c"\n' > "$WORK/vw/stage/1-SeedDef.csv"
printf 'table_name,column_name,data_type,max_length,is_nullable,ordinal\nv_names,id,int,,NO,1\n' > "$WORK/vw/stage/2-SeedSchema.csv"
RUN absorb "$WORK"/vw/stage/*.csv --corpus "$WORK/vw/corpus" >/dev/null 2>&1
check "seeding on a view keeps the view's definition" "$(cat "$WORK/vw/corpus/v_names.sql" 2>/dev/null)" "create view dbo.v_names"
mkdir -p "$WORK/vf"
printf 'create procedure dbo.p as select * from dbo.v_maybe;\n' > "$WORK/vf/p.sql"
RUN extract "$WORK/vf" "$WORK/vf/g.json" "$WORK/vf/f.json" >/dev/null 2>&1
RUN generate "$WORK/vf/f.json" "$WORK/vf/stage" >/dev/null 2>&1
check "an undefined name read like a table is also asked for as a module" "$(cat "$WORK"/vf/stage/*-ProcDefs.sql 2>/dev/null)" "o.name in ('v_maybe')"

echo "== seed names and next steps =="
RUN seed dbo.Orders "$WORK/sn1" >/dev/null 2>&1
check "seed dbo.Orders looks for orders" "$(cat "$WORK"/sn1/*-SeedDef.sql 2>/dev/null)" "o.name in ('orders')"
RUN seed '[dbo].[Order Details]' "$WORK/sn2" >/dev/null 2>&1
check "seed [dbo].[Order Details] looks for order details" "$(cat "$WORK"/sn2/*-SeedDef.sql 2>/dev/null)" "o.name in ('order details')"
out=$(RUN round "$WORK/vf" 2>&1)
case "$out" in *"dotnet run -- "*) fail "round's next step is not tied to the source folder";; *) ok "round's next step is not tied to the source folder";; esac
mkdir -p "$WORK/sqf"
printf 'CREATE VIEW v AS SELECT * FROM missing_t;\n' > "$WORK/sqf/s.sql"
out=$(RUN round "$WORK/sqf" --dialect sqlite 2>&1)
[ -d "$WORK/sqf/_next" ] && fail "round --dialect sqlite stages no SQL Server queries" || ok "round --dialect sqlite stages no SQL Server queries"
check "and says what to do instead" "$out" "the pull queries are written for SQL Server"

echo "== quiet failures =="
mkdir -p "$WORK/blank"
printf 'object_name,object_type,d00\nsecret_proc,SQL_STORED_PROCEDURE,\nokproc,SQL_STORED_PROCEDURE,create procedure okproc as select 1\n' > "$WORK/blank/defs.csv"
out=$(RUN absorb "$WORK/blank/defs.csv" --corpus "$WORK/blank/corpus" 2>&1)
check "a definition that comes back empty is named" "$out" "EMPTY definition, left UNRESOLVED: secret_proc"

echo "== names that are not local objects (t-sql) =="
mkdir -p "$WORK/cte"
printf 'create procedure dbo.p as begin with orders as (select * from dbo.orders where id > 1) select * from orders; select * from (select * from dbo.customers) customers; end\n' > "$WORK/cte/p.sql"
RUN extract "$WORK/cte" "$WORK/cte/g.json" "$WORK/cte/f.json" >/dev/null 2>&1
front=$(tr -d ' \n' < "$WORK/cte/f.json")
check "a CTE or derived table named like its source keeps the real read" "$front" '"frontier_tables":["customers","orders"]'
mkdir -p "$WORK/xdb"
printf 'create table dbo.orders (id int);\ngo\ncreate table dbo.t (id int);\ngo\ncreate procedure dbo.p as begin select * from dbo.t; select * from archive_db.dbo.orders; select name from sys.objects; end\n' > "$WORK/xdb/x.sql"
RUN extract "$WORK/xdb" "$WORK/xdb/g.json" "$WORK/xdb/f.json" >/dev/null 2>&1
graph=$(cat "$WORK/xdb/g.json")
check "another database's table is drawn under its full name" "$graph" '"source":"p","target":"archive_db.dbo.orders"'
case "$graph" in *'"source":"p","target":"orders"'*) fail "no false edge to the local table of the same name";; *) ok "no false edge to the local table of the same name";; esac
check "neither it nor sys.objects lands on the frontier" "$(tr -d ' \n' < "$WORK/xdb/f.json")" '"frontier_procs":[],"frontier_tables":[]'

echo "== sqlite: a schema dump closes with no pull =="
mkdir -p "$WORK/sq"
cat > "$WORK/sq/schema.sql" <<'SQL'
CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);
CREATE TABLE products (id INTEGER PRIMARY KEY, title TEXT);
CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), total REAL);
CREATE TABLE order_items (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), product_id INTEGER REFERENCES products(id), qty INTEGER);
CREATE TABLE audit_log (id INTEGER PRIMARY KEY, what TEXT);
CREATE VIEW v_order_totals AS WITH x AS (SELECT order_id, sum(qty) q FROM order_items GROUP BY order_id) SELECT o.id, x.q FROM orders o JOIN x ON x.order_id = o.id
/* v_order_totals(id,q) */;
CREATE TRIGGER trg_orders_ins AFTER INSERT ON orders BEGIN INSERT INTO audit_log (what) VALUES ('order'); END;
SQL
out=$(RUN round "$WORK/sq" --dialect sqlite 2>&1); rc=$?
check "a CTE in a view is not a phantom table (7 nodes, 7 edges)" "$out" "nodes:7 edges:7"
check "the dump closes" "$out" "OK: single connected component"
[ $rc -eq 0 ] && ok "round on the dump exits 0" || fail "round on the dump exits 0 (got $rc)"

echo "== state files that do not parse =="
mkdir -p "$WORK/st1"
printf 'create table dbo.hub (id int);\ngo\ncreate procedure dbo.p as select * from dbo.hub;\n' > "$WORK/st1/x.sql"
printf '[\n  "usp_a",\n  "usp_' > "$WORK/st1/_referencers.json"
out=$(RUN extract "$WORK/st1" 2>&1); rc=$?
check "a cut-off _referencers.json is an error that names the file" "$out" "_referencers.json"
case "$out" in *"Closure holds"*) fail "and is never read as 'no referencers'";; *) ok "and is never read as 'no referencers'";; esac
[ $rc -eq 1 ] && ok "extract exits 1 on it" || fail "extract exits 1 on it (got $rc)"
mkdir -p "$WORK/st2"
cp "$WORK/st1/x.sql" "$WORK/st2/x.sql"
printf '[{"fk_table":"kid","fk_col' > "$WORK/st2/_fk_edges.json"
out=$(RUN extract "$WORK/st2" 2>&1); rc=$?
check "a cut-off _fk_edges.json is an error that names the file" "$out" "_fk_edges.json"
[ $rc -eq 1 ] && ok "extract exits 1 on it too" || fail "extract exits 1 on it too (got $rc)"

echo "== a pull that returns only foreign keys =="
mkdir -p "$WORK/fko/corpus"
printf 'create table [kid] (\n      [id] int not null\n    , [hub_id] int\n)\n' > "$WORK/fko/corpus/kid.sql"
printf 'create table [hub] (\n      [id] int not null\n)\n' > "$WORK/fko/corpus/hub.sql"
printf 'fk_table,fk_column,pk_table,pk_column\nkid,hub_id,hub,id\n' > "$WORK/fko/fk.csv"
out=$(RUN absorb "$WORK/fko/fk.csv" --corpus "$WORK/fko/corpus" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "absorbing only foreign keys is a success" || fail "absorbing only foreign keys is a success (got exit $rc)"
check "and says what it did" "$out" "1 foreign keys added"
case "$out" in *"nothing absorbed"*) fail "and does not say nothing was absorbed";; *) ok "and does not say nothing was absorbed";; esac
check "the key is in the table's DDL" "$(cat "$WORK/fko/corpus/kid.sql")" "add foreign key ([hub_id]) references [hub]"

echo "== an empty definition stays unresolved =="
# the module catalog says `hidden` is a view and returns no text for it (no permission, or
# encrypted); the column catalog still lists its columns. it must not become a made-up table.
hid() { # hid <dir>
  mkdir -p "$1"
  printf 'object_name,object_type,d00\nconsumer,SQL_STORED_PROCEDURE,create procedure dbo.consumer as select id from dbo.hidden\nhidden,VIEW,\n' > "$1/defs.csv"
  printf 'table_name,column_name,ordinal,data_type,max_length,is_nullable\nhidden,id,1,int,,NO\n' > "$1/cols.csv"
}
for order in "defs cols" "cols defs"; do
  d="$WORK/hid_${order// /_}"; hid "$d"; o=($order)
  RUN absorb "$d/${o[0]}.csv" "$d/${o[1]}.csv" --corpus "$d/corpus" >/dev/null 2>&1
  [ -f "$d/corpus/hidden.sql" ] && fail "($order) no table is invented for a view with an empty definition" || ok "($order) no table is invented for a view with an empty definition"
  out=$(RUN extract "$d/corpus" 2>&1); rc=$?
  check "($order) extract lists it as unresolved" "$out" "UNRESOLVED: 1 with an empty definition: hidden"
  [ $rc -eq 2 ] && ok "($order) and the closure stays open" || fail "($order) and the closure stays open (got exit $rc)"
done
RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
[ -f "$d/corpus/hidden.sql" ] && fail "its columns arriving again in a later round still invent nothing" || ok "its columns arriving again in a later round still invent nothing"
printf 'object_name,object_type,d00\nhidden,VIEW,create view dbo.hidden as select 1 as id\n' > "$d/real.csv"
RUN absorb "$d/real.csv" --corpus "$d/corpus" >/dev/null 2>&1
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
check "a real body clears it" "$out" "OK: single connected component"
case "$out" in *"UNRESOLVED"*) fail "and it is no longer listed";; *) ok "and it is no longer listed";; esac
[ $rc -eq 0 ] && ok "and extract exits 0" || fail "and extract exits 0 (got $rc)"

echo "== an alias does not hide a real table =="
mkdir -p "$WORK/al1"
printf 'create table dbo.localtab (id int);\ngo\ncreate procedure dbo.p as begin select * from dbo.localtab as orders; select * from dbo.orders; end\n' > "$WORK/al1/x.sql"
out=$(RUN extract "$WORK/al1" "$WORK/al1/g.json" "$WORK/al1/f.json" 2>&1); rc=$?
check "a schema-qualified name is a real read even when an alias has the same name" "$(tr -d ' \n' < "$WORK/al1/f.json")" '"frontier_tables":["orders"]'
[ $rc -eq 2 ] && ok "and the closure stays open for it" || fail "and the closure stays open for it (got exit $rc)"
mkdir -p "$WORK/al2"
printf 'create table dbo.localtab (id int);\ngo\ncreate procedure dbo.p as begin select * from dbo.localtab as items; select * from items; end\n' > "$WORK/al2/x.sql"
RUN extract "$WORK/al2" "$WORK/al2/g.json" "$WORK/al2/f.json" >/dev/null 2>&1
check "an alias does not reach into the next statement" "$(tr -d ' \n' < "$WORK/al2/f.json")" '"frontier_tables":["items"]'
mkdir -p "$WORK/al3"
printf 'create table dbo.localtab (id int);\ngo\ncreate procedure dbo.p as update a set id = 1 from dbo.localtab a;\n' > "$WORK/al3/x.sql"
RUN extract "$WORK/al3" "$WORK/al3/g.json" "$WORK/al3/f.json" >/dev/null 2>&1
check "inside its own statement an alias still resolves to its table" "$(cat "$WORK/al3/g.json")" '"source":"p","target":"localtab","relation":"writes"'
check "and leaves no phantom table named after the alias" "$(tr -d ' \n' < "$WORK/al3/f.json")" '"frontier_tables":[]'
mkdir -p "$WORK/al4"
printf 'create table dbo.localtab (id int);\ngo\ncreate procedure dbo.p as begin with c as (select id from dbo.localtab) select * from c join (select id from dbo.localtab) d on d.id = c.id; end\n' > "$WORK/al4/x.sql"
out=$(RUN extract "$WORK/al4" "$WORK/al4/g.json" "$WORK/al4/f.json" 2>&1)
check "a CTE and a derived table are still not tables in their own statement" "$out" "FRONTIER: 0 undefined procs, 0 undefined tables"

echo "== exit 2 says which condition failed =="
out=$(RUN extract "$ROOT/examples/adventureworks/step1-seed" "$WORK/e2a.json" "$WORK/e2af.json" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "an open frontier exits 2" || fail "an open frontier exits 2 (got $rc)"
check "and says it is the closure verdict, not a crash" "$out" "exit 2: the closure check did not pass (a verdict, not a crash)"
check "and names the condition with its count" "$out" "open frontier: 7 names referenced but not defined (0 procs, 7 tables"
case "$out" in *"parse failed:"*) fail "and does not blame a parse";; *) ok "and does not blame a parse";; esac
mkdir -p "$WORK/e2b"
printf 'create table dbo.a (id int);\ngo\ncreate view dbo.v as select * from dbo.a;\n' > "$WORK/e2b/good.sql"
printf 'create procedure dbo.p as select * frm dbo.a a a a;\n' > "$WORK/e2b/broken_proc.sql"
out=$(RUN extract "$WORK/e2b" "$WORK/e2b/g.json" "$WORK/e2b/f.json" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "a failed parse exits 2" || fail "a failed parse exits 2 (got $rc)"
check "and names the file that did not parse" "$out" "parse failed: 1 file: broken_proc.sql"
case "$out" in *"open frontier:"*) fail "and does not blame the frontier";; *) ok "and does not blame the frontier";; esac
mkdir -p "$WORK/e2c"
printf 'CREATE TABLE t (id INTEGER);\nFROB NICATE t;\n' > "$WORK/e2c/dump.sql"
out=$(RUN extract "$WORK/e2c" "$WORK/e2c/g.json" "$WORK/e2c/f.json" --dialect sqlite 2>&1)
check "the sqlite parser names its file too" "$out" "parse failed: 1 file: dump.sql"

echo "== each round's files are a batch of their own =="
# two rounds into the same _next/ folder, a second apart. the old files stay on disk; the
# pattern the tool prints for the adapter and for absorb must match the current batch only.
B="$WORK/batch"; mkdir -p "$B"
RUN seed Orders "$B/stage" >/dev/null 2>&1
answer "$B/stage"
RUN absorb "$B"/stage/*.csv --corpus "$B/corpus" >/dev/null 2>&1
out1=$(RUN round "$B/corpus" 2>&1)
pat1=$(printf '%s\n' "$out1" | sed -n 's/.*sql-spider absorb \(.*\) --corpus.*/\1/p' | tail -1)
check "round says how many query files it staged" "$out1" "staged 3 query files in this batch"
for q in ${pat1%.csv}.sql; do fake_db "$ROOT/tests/fixtures/shop" "$q" > "${q%.sql}.csv"; done
RUN absorb "$pat1" --corpus "$B/corpus" >/dev/null 2>&1
sleep 1
out2=$(RUN round "$B/corpus" 2>&1)
pat2=$(printf '%s\n' "$out2" | sed -n 's/.*sql-spider absorb \(.*\) --corpus.*/\1/p' | tail -1)
ondisk=$(ls "$B"/corpus/_next/*.sql 2>/dev/null | wc -l | tr -d ' ')
matched=$(ls ${pat2%.csv}.sql 2>/dev/null | wc -l | tr -d ' ')
[ "$ondisk" = "6" ] && ok "both rounds' query files are still on disk (6)" || fail "both rounds' query files are still on disk (got $ondisk)"
[ "$matched" = "3" ] && ok "the printed pattern matches only the current round's 3" || fail "the printed pattern matches only the current round's 3 (matched $matched with '$pat2')"
[ -n "$pat1" ] && [ "$pat1" != "$pat2" ] && ok "and differs from the previous round's pattern" || fail "and differs from the previous round's pattern ('$pat1' vs '$pat2')"
old=$(ls ${pat1%.csv}.sql 2>/dev/null | head -1)
case " $(ls ${pat2%.csv}.sql 2>/dev/null | tr '\n' ' ')" in *" $old "*) fail "no file of the earlier round matches it";; *) ok "no file of the earlier round matches it";; esac
check "the adapter lines name the current batch" "$out2" "run each ${pat2%.csv}.sql"

echo "== absorb never touches a file it did not write =="
# snap <dir>: checksum of every file in the folder. kept <dir> <before>: every file that was
# there before is still there, byte for byte.
snap() { (cd "$1" 2>/dev/null && for f in *; do [ -f "$f" ] && cksum "$f"; done) | LC_ALL=C sort; }
kept() { local now; now=$(snap "$1"); while IFS= read -r line; do [ -z "$line" ] && continue; case "$now" in *"$line"*) ;; *) return 1;; esac; done <<< "$2"; return 0; }
blankrow() { printf 'object_name,object_type,d00\nhidden,VIEW,\n' > "$1"; }
realrow()  { printf 'object_name,object_type,d00\nhidden,VIEW,create view dbo.hidden as select 1 as id\n' > "$1"; }
colsrow()  { printf 'table_name,column_name,ordinal,data_type,max_length,is_nullable\nhidden,id,1,int,,NO\n' > "$1"; }

# a table file written by hand, then a pull that says the name is a view with no text
d="$WORK/keep_hand"; mkdir -p "$d/corpus"; blankrow "$d/blank.csv"
printf 'create proc dbo.p as select id from dbo.hidden;\n' > "$d/corpus/p.sql"
printf 'create table [hidden] (id int primary key); -- written by hand\n' > "$d/corpus/hidden.sql"
before=$(snap "$d/corpus")
RUN absorb "$d/blank.csv" --corpus "$d/corpus" >/dev/null 2>&1
kept "$d/corpus" "$before" && ok "a hand-written file survives an empty definition for its name" || fail "a hand-written file survives an empty definition for its name"
[ -f "$d/corpus/_unresolved.json" ] && fail "and the name is not marked unresolved: the folder holds a definition for it" || ok "and the name is not marked unresolved: the folder holds a definition for it"

# a real view already held, then an empty definition for it
d="$WORK/keep_view"; mkdir -p "$d/corpus"; blankrow "$d/blank.csv"
printf 'create proc dbo.p as select id from dbo.hidden;\n' > "$d/corpus/p.sql"
printf 'create view dbo.hidden as select 1 as id;\n' > "$d/corpus/hidden.sql"
before=$(snap "$d/corpus")
RUN absorb "$d/blank.csv" --corpus "$d/corpus" >/dev/null 2>&1
kept "$d/corpus" "$before" && ok "a real view already held survives an empty definition for its name" || fail "a real view already held survives an empty definition for its name"
[ -f "$d/corpus/_unresolved.json" ] && fail "a name with a real body is never written to _unresolved.json" || ok "a name with a real body is never written to _unresolved.json"
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "and extract still reports closure for it" || fail "and extract still reports closure for it (got exit $rc)"

# the two csv orders, with other files already in the folder
for order in "blank cols" "cols blank"; do
  d="$WORK/keep_${order// /_}"; mkdir -p "$d/corpus"; blankrow "$d/blank.csv"; colsrow "$d/cols.csv"; o=($order)
  printf 'create proc dbo.p as select id from dbo.hidden;\n' > "$d/corpus/p.sql"
  printf 'create table dbo.other (id int); -- mine\n' > "$d/corpus/other.sql"
  before=$(snap "$d/corpus")
  RUN absorb "$d/${o[0]}.csv" "$d/${o[1]}.csv" --corpus "$d/corpus" >/dev/null 2>&1
  kept "$d/corpus" "$before" && ok "($order) every file that was there is unchanged" || fail "($order) every file that was there is unchanged"
  [ -f "$d/corpus/hidden.sql" ] && fail "($order) and no table is made up" || ok "($order) and no table is made up"
done

# columns alone in one pull make a table; a LATER pull says the name is a view with no text.
# the table is not ours to delete any more, but the name is unresolved and that decides.
d="$WORK/keep_later"; mkdir -p "$d/corpus"; blankrow "$d/blank.csv"; colsrow "$d/cols.csv"; realrow "$d/real.csv"
printf 'create proc dbo.p as select id from dbo.hidden;\n' > "$d/corpus/p.sql"
RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
before=$(snap "$d/corpus")
RUN absorb "$d/blank.csv" --corpus "$d/corpus" >/dev/null 2>&1
kept "$d/corpus" "$before" && ok "a table made by an earlier pull is not deleted by a later empty definition" || fail "a table made by an earlier pull is not deleted by a later empty definition"
check "but the name is recorded as unresolved" "$(cat "$d/corpus/_unresolved.json" 2>/dev/null)" '"hidden"'
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "and an unresolved name keeps extract at exit 2 even with a file for it" || fail "and an unresolved name keeps extract at exit 2 even with a file for it (got exit $rc)"
check "extract lists it" "$out" "UNRESOLVED: 1 with an empty definition: hidden"
RUN absorb "$d/real.csv" --corpus "$d/corpus" >/dev/null 2>&1
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "until a real body arrives and clears it" || fail "until a real body arrives and clears it (got exit $rc)"
check "the real body replaced the made-up table" "$(cat "$d/corpus/hidden.sql")" "create view dbo.hidden"

# columns for a name whose file is already there never rewrite it
d="$WORK/keep_cols"; mkdir -p "$d/corpus"; colsrow "$d/cols.csv"
printf 'create table [hidden] (id int primary key); -- written by hand\n' > "$d/corpus/hidden.sql"
before=$(snap "$d/corpus")
RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
kept "$d/corpus" "$before" && ok "columns never rewrite a table file that is already there" || fail "columns never rewrite a table file that is already there"

# even a real definition from the database does not rewrite a file that is not a stand-in
d="$WORK/keep_real"; mkdir -p "$d/corpus"; realrow "$d/real.csv"
printf 'create table [hidden] (id int primary key); -- written by hand\n' > "$d/corpus/hidden.sql"
before=$(snap "$d/corpus")
out=$(RUN absorb "$d/real.csv" --corpus "$d/corpus" 2>&1)
kept "$d/corpus" "$before" && ok "a pulled definition does not rewrite a file that was already there" || fail "a pulled definition does not rewrite a file that was already there"
check "and absorb says it differs and was left alone" "$out" "1 differ from the file already there, left alone: hidden"

echo "== a changed definition is replaced only with --replace =="
# five procs already on disk. the pull brings all five again: p1..p3 unchanged (p2's file has
# CRLF line ends, the pull has LF), p4 and p5 changed by one character.
mkrefresh() { # mkrefresh <dir>
  mkdir -p "$1/corpus"
  printf 'create table dbo.t (id int);\n' > "$1/corpus/t.sql"
  for i in 1 3 4 5; do printf 'create procedure dbo.p%s as\nselect id from dbo.t where id = 1' $i > "$1/corpus/p$i.sql"; done
  printf 'create procedure dbo.p2 as\r\nselect id from dbo.t where id = 1' > "$1/corpus/p2.sql"
  { printf 'object_name,object_type,d00\n'
    for i in 1 2 3; do printf 'p%s,SQL_STORED_PROCEDURE,"create procedure dbo.p%s as\nselect id from dbo.t where id = 1"\n' $i $i; done
    for i in 4 5; do printf 'p%s,SQL_STORED_PROCEDURE,"create procedure dbo.p%s as\nselect id from dbo.t where id = 2"\n' $i $i; done
  } > "$1/defs.csv"
}
d="$WORK/refresh"; mkrefresh "$d"
before=$(snap "$d/corpus")
out=$(RUN absorb "$d/defs.csv" --corpus "$d/corpus" 2>&1); rc=$?
kept "$d/corpus" "$before" && ok "without --replace no file on disk changes" || fail "without --replace no file on disk changes"
check "the names that differ are listed with a count" "$out" "2 differ from the file already there, left alone: p4, p5"
case "$out" in *p1*|*p2*|*p3*) fail "an unchanged definition is not mentioned (CRLF and LF are the same text)";; *) ok "an unchanged definition is not mentioned (CRLF and LF are the same text)";; esac
check "absorb prints the stale verdict" "$out" "stale: 2 definitions differ from what was pulled; rerun absorb with --replace to take them"
[ $rc -eq 2 ] && ok "and exits 2" || fail "and exits 2 (got $rc)"
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "a later extract still knows and exits 2" || fail "a later extract still knows and exits 2 (got $rc)"
check "with stale as its own named condition" "$out" "stale: 2 definitions differ from what was pulled; rerun absorb with --replace to take them: p4, p5"
case "$out" in *"open frontier:"*|*"parse failed:"*) fail "and no other condition is blamed";; *) ok "and no other condition is blamed";; esac
p2before=$(cksum < "$d/corpus/p2.sql")
out=$(RUN absorb "$d/defs.csv" --corpus "$d/corpus" --replace 2>&1); rc=$?
check "--replace says how many were replaced" "$out" "replaced 2 definitions that differed: p4, p5"
[ $rc -eq 0 ] && ok "and exits 0" || fail "and exits 0 (got $rc)"
check "the changed body is on disk" "$(cat "$d/corpus/p4.sql")" "where id = 2"
[ "$(cksum < "$d/corpus/p2.sql")" = "$p2before" ] && ok "an unchanged file is not rewritten even with --replace" || fail "an unchanged file is not rewritten even with --replace"
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "extract is clean again" || fail "extract is clean again (got $rc)"
case "$out" in *"stale:"*) fail "and no longer reports stale";; *) ok "and no longer reports stale";; esac

echo "== the stand-in marker, whatever the line endings =="
# a stand-in table built from columns, its line endings changed by an editor or by git, then
# the module catalog says the name is a view with no text. it is still a stand-in: unresolved.
for le in lf crlf cr; do
  d="$WORK/le_$le"; mkdir -p "$d"; colsrow "$d/cols.csv"; blankrow "$d/blank.csv"
  RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
  f="$d/corpus/hidden.sql"
  case $le in
    crlf) awk '{ printf "%s\r\n", $0 }' "$f" > "$f.new" && mv "$f.new" "$f";;
    cr)   tr '\n' '\r' < "$f" > "$f.new" && mv "$f.new" "$f";;
  esac
  printf 'create procedure dbo.p as select id from dbo.hidden\n' > "$d/corpus/p.sql"
  RUN absorb "$d/blank.csv" --corpus "$d/corpus" >/dev/null 2>&1
  out=$(RUN extract "$d/corpus" 2>&1); rc=$?
  check "($le) a stand-in is recognised and the name stays unresolved" "$out" "UNRESOLVED: 1 with an empty definition: hidden"
  [ $rc -eq 2 ] && ok "($le) and extract exits 2" || fail "($le) and extract exits 2 (got $rc)"
done

echo "== a stand-in is disposable, a file without the marker is yours =="
d="$WORK/standin"; mkdir -p "$d"; colsrow "$d/cols.csv"; blankrow "$d/blank.csv"; realrow "$d/real.csv"
RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
f="$d/corpus/hidden.sql"
check "the stand-in says on its first lines that edits to it are lost" "$(head -3 "$f")" "edits to it are lost"
check "and how to keep an edited version" "$(head -3 "$f")" "delete the first line"
printf -- '-- my note\n' >> "$f"
RUN absorb "$d/real.csv" --corpus "$d/corpus" >/dev/null 2>&1
check "a stand-in with a note added is still replaced by the real definition" "$(cat "$f")" "create view dbo.hidden"
d="$WORK/mine"; mkdir -p "$d"; colsrow "$d/cols.csv"; blankrow "$d/blank.csv"; realrow "$d/real.csv"
RUN absorb "$d/cols.csv" --corpus "$d/corpus" >/dev/null 2>&1
f="$d/corpus/hidden.sql"
tail -n +2 "$f" > "$f.new" && mv "$f.new" "$f"        # the user removes the marker line
before=$(snap "$d/corpus")
RUN absorb "$d/blank.csv" --corpus "$d/corpus" >/dev/null 2>&1
[ -f "$d/corpus/_unresolved.json" ] && fail "with the marker line removed the file is a real definition (not unresolved)" || ok "with the marker line removed the file is a real definition (not unresolved)"
out=$(RUN absorb "$d/real.csv" --corpus "$d/corpus" 2>&1)
kept "$d/corpus" "$before" && ok "and a pulled definition does not replace it" || fail "and a pulled definition does not replace it"
check "it is listed as differing instead" "$out" "1 differ from the file already there, left alone: hidden"

echo "== stale: round's exit code, and what clears it =="
d="$WORK/stale"; mkdir -p "$d/corpus"
printf 'create table dbo.t (id int);\n' > "$d/corpus/t.sql"
printf 'create proc dbo.consumer as select * from dbo.t join dbo.unknown u on u.id = t.id\n' > "$d/corpus/consumer.sql"
printf 'object_name,object_type,d00\nconsumer,SQL_STORED_PROCEDURE,create proc dbo.consumer as select id from dbo.t\n' > "$d/changed.csv"
RUN absorb "$d/changed.csv" --corpus "$d/corpus" >/dev/null 2>&1
out=$(RUN round "$d/corpus" 2>&1); rc=$?
check "a round with a stale file still stages its pulls" "$out" "staged 3 query files in this batch"
check "and says the run is not clean because of stale" "$out" "exit 2 (a verdict, not a crash): the pulls above are staged, and the run is not clean: stale: 1 definition differs"
[ $rc -eq 2 ] && ok "and exits 2" || fail "and exits 2 (got $rc)"
mv "$d/corpus/consumer.sql" "$d/saved.sql"
out=$(RUN absorb "$d/changed.csv" --corpus "$d/corpus" --replace 2>&1); rc=$?
[ -f "$d/corpus/_stale.json" ] && fail "a body written to a new file clears the stale name" || ok "a body written to a new file clears the stale name"
[ $rc -eq 0 ] && ok "and that absorb exits 0" || fail "and that absorb exits 0 (got $rc)"
out=$(RUN extract "$d/corpus" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "and extract is clean" || fail "and extract is clean (got $rc)"

echo
echo "== results: $PASS passed, $FAIL failed =="
[ $FAIL -eq 0 ] || exit 1
