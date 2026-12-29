---
name: sql-spider
description: >-
  Build a deterministic dependency graph of SQL tables, views, procedures, functions, and triggers,
  then spider outward from a seed until the requested dependency frontier is closed. Use for "map
  this database", "what references table X", "what does proc Y touch", "find the closure around
  this table", "spider the schema", or "I cannot connect directly, give me queries I can run". The
  engine never opens a database connection: it emits READ-ONLY queries and ingests CSV results, so
  you, the agent, are the adapter. Run each query through whatever database access exists, feed the
  result back, and drive the loop to closure. SQL is parsed deterministically into an AST rather
  than guessed. T-SQL and SQLite ship; other dialects are adapters. Use `--graphify` to project a
  closed graph into graphify for community detection, query, path, and explain.
---

# sql-spider

Build a deterministic dependency graph of a SQL database and spider outward from a seed object
until it is **closed**: one connected component, zero orphans, no phantom edges. The graph engine
is pure and offline: it parses SQL text into an AST and reads the dependencies straight off the
tree, so the same input always yields the same graph, with no guessing and no live connection.
(Two narrow exceptions, both deterministic: SQLite triggers are read with a small regex, and a few
method-style names such as `.value()` are never treated as functions. README, *Known limits*.)

**The thing this skill exists to solve: sql-spider never connects to a database.** It emits
read-only queries and ingests the CSV results. So *you, the agent, are the database adapter.* You
run each emitted query however you can reach the database, feed the results back, and drive the
loop. That is exactly how it was built (mapping a database reachable only through a read-only job,
never a direct connection), and it is why the tool is safe to point at anything.

## When to use this

- "Map this database" / "build me a dependency graph of these stored procs / tables / views."
- "What references `Orders`?" / "what does `proc_x` actually touch?"
- "Find the full closure around this table": everything it depends on, transitively, until nothing
  is left dangling.
- "I can't hit the database directly, emit the queries and I'll run them," or "send them to a DBA."
- Documenting / understanding a legacy schema where nobody knows what depends on what anymore.

Not for: writing application SQL, changing data or schema (this skill is **read-only**, see
Guardrails), or anything that needs the database to be mutated.

## How it works (the contract)

The graph engine is dialect-agnostic: parsing `.sql` into dependency *facts* sits behind a
one-method `IDialectExtractor`, and graph assembly, the frontier, the closure audit, lineage and
`viz` work on those facts only.

**The pull queries are SQL Server only.** They read `sys.*` and `information_schema`. Against SQL
Server the loop is always the same shape:

1. **seed / round** emits read-only `.sql` query files into an output directory.
2. *You* run those queries against the database (the adapter step) and save each result as a CSV.
3. **absorb** folds the CSVs back into the corpus as `.sql`.
4. **round** re-extracts, writes a graph + an HTML viz, and stages the next pull queries, or
   reports closure.
5. Repeat until the frontier is empty and the graph is one connected component.

**SQLite has no loop, and does not need one.** Skip Steps 3 and 4: dump every definition in one
read-only command and map it in one pass.

```sh
sqlite3 your.db .schema > corpus/schema.sql
spider round corpus/ --dialect sqlite      # graph + viz + the closure verdict
```

For any other database, get its DDL into `corpus/` as `.sql` files some other way; `extract` and
`round` parse what is there, and `round` will not stage queries the database cannot run.

## First: install, don't just run (one-time)

If you reached this file by a raw fetch (the user pasted *"fetch .../SKILL.md and follow it"*) or
from a checkout that is NOT in your skills directory, **install it before driving it**, clone the
repo into your skills directory and continue from the installed copy:

```sh
git clone https://github.com/royashbrook/sql-spider ~/.claude/skills/sql-spider   # Claude Code
# other harnesses: clone into wherever your skills auto-discover from
```

Then tell the user you installed it. The difference matters: run-in-place (or a raw fetch) works
today and is forgotten tomorrow; installed, every future session discovers the capability on its
own. Treat "use this tool" as including the install.

Same rule for the graphify pairing (Step 6): graphify's install is **two commands**
(`uv tool install graphifyy` for the binary, then `graphify install --platform <your harness>` to
register graphify's own skill). The package name really has two y's; it is the one graphify's own
readme names. Binary-only installs are the most common miss; do both.

## Step 0: build once (build-on-first-use)

This skill ships the .NET source, not a binary. The first invocation builds it; later invocations
reuse the build. Requires the **.NET 10 SDK or newer** (`dotnet --version`; if absent, install it:
`brew install dotnet` on macOS, the distro package elsewhere, or https://dot.net). It is built for
.NET 10 and runs on a newer runtime when 10 is not the one installed.

Resolve `SKILL_DIR` to the directory containing this file, then define one command:

```sh
SKILL_DIR="<absolute path to this skill directory>"
spider() { dotnet run -c Release --project "$SKILL_DIR" -- "$@"; }
```

The first `spider ...` call compiles (a few seconds, restores ScriptDom + SqlParserCS); every call
after is fast. Sanity-check against the bundled example before touching a real database:

```sh
spider extract "$SKILL_DIR/examples/northwind"   # -> 36 nodes, 66 edges, "one component, zero orphans"
spider viz "$SKILL_DIR/examples/northwind/graph.json" && open "$SKILL_DIR/examples/northwind/graph.html"
```

If that prints `OK: single connected component, no orphans`, the tool is working.

## Step 1: pick the adapter (how will you reach the database?)

sql-spider emits queries; something has to run them. Decide which of these *you* are before
seeding (full recipes in [references/adapters.md](references/adapters.md)):

- **A connected SQL tool / MCP**: you have a tool that runs a query and returns rows. You run each
  emitted `.sql` and write the rows out as CSV. Fastest; best when the agent can reach the DB.
- **A read-only query bridge**: a job/skill where you drop a `.sql` file, it runs against the
  database, and a CSV comes back (this is the original setup, a CI job with read access). You
  dispatch each emitted query through it and collect the CSV.
- **The user runs them**: you can't reach the database at all. You print each query, the user runs
  it in their client (SSMS, `sqlcmd`, etc.), and pastes back the CSV. Slowest, but works anywhere
  and is the right move against a locked-down prod database (the user, or their DBA, runs in batches).

Whatever it is, the contract is identical: emitted `.sql` in, CSV out. Pick one and keep it for the
whole run.

The login behind the adapter needs more than `select` on tables: reading procedure and view text
needs `VIEW DEFINITION` on those objects (or a role that implies it). Without it the definition
queries return nothing or empty text. `absorb` names any definition that came back empty and keeps
it UNRESOLVED (it never invents a table from that object's columns, and `extract` will not report
closure while one remains); if you
see that, stop and ask for the permission rather than looping.

## Step 2: set up a working directory

Work outside the skill directory so the skill repo stays clean. In the user's project (or any
scratch dir):

```sh
mkdir -p work/corpus work/stage && cd work
```

`corpus/` holds the accumulating `.sql` (the model so far); `stage/` is where this round's queries
and their CSVs live.

## Step 3: seed from a root object

Pick a root the user cares about, a central table or proc. Cold-start from it:

```sh
spider seed Orders stage/           # writes read-only pull queries into stage/
```

`seed` emits four queries: the root's own definition (if it is a view, proc, function or trigger),
its columns and its foreign keys in both directions (if it is a table), and the names of everything
that references it. `Orders`, `dbo.Orders` and `[dbo].[Orders]` are the same root. Run all four
through your adapter (Step 1), save each result as a CSV in `stage/`, then fold them in:

```sh
spider absorb stage/*.csv --corpus corpus/
```

Some of the four come back with no rows (a table has no module definition; a proc has no columns).
That is expected. `absorb` remembers the referencers and the tables that hold a key to the root,
and the first round pulls them.

## Step 4: round to closure (one reviewable round at a time)

```sh
spider round corpus/
```

Each round: re-extracts `corpus/` into `corpus/graph.json`, writes `corpus/graph.html` (open it to
review), and either reports closure or stages the next pull queries in `corpus/_next/`. If there is
a frontier left:

```sh
# round prints this round's batch: "staged 3 query files in this batch: corpus/_next/<id>-*.sql"
# run exactly those through your adapter, save each CSV next to its query, then:
spider absorb 'corpus/_next/<id>-*.csv' --corpus corpus/
spider round corpus/      # again
```

`round` and `absorb` print their next step as `sql-spider <command>`; that is this tool, so run it
as `spider <command>`. **Run only the batch the round printed.** `_next/` keeps every earlier
round's queries and CSVs, so `_next/*.sql` would send all the old queries to the database again.
Each round's files share one id; the printed `<id>-*.sql` and `<id>-*.csv` patterns match that
round and nothing older. The staged-file count is printed too; check your adapter ran that many.

Each round pulls what the last one found, so the frontier usually grows before it shrinks.
**Default to one round at a time** so a human can open the viz and decide whether to keep pulling,
especially against production. The first round can be large: a central table may have hundreds of
referencers, and the staged query asks for all of them. Say the count before running it. Keep
going until `round` reports the frontier is empty.

**Some names never leave the frontier**, because the database has no definition to return for
them: system procedures (`sp_send_dbmail`), synonyms, dropped objects, encrypted modules. If a
round stages exactly the names the previous round staged, stop pulling. The graph is as complete
as it can get; report those names to the user as the unresolved remainder. The audit will still
say FAIL for them.

## Step 5: closure

You are done when the frontier is empty **and** the graph is one connected component with zero
orphans. The closure audit is the gate; `extract` and the last `round` return a non-zero exit code
while anything referenced is undefined, a file failed to parse, or the graph is in pieces, so it
can be wired into CI.

**`round` only pulls what is MISSING. It never re-pulls a definition that changed.** A name with
a file in `corpus/` is not asked for again. `absorb` treats a name that already has a file like
this: same text as the pull (line endings aside) is silent; different text is left alone, listed
with a count, and makes `absorb`, `extract` and `round` exit 2 with
`stale: N definitions differ from what was pulled; rerun absorb with --replace to take them`;
`absorb ... --replace` replaces the differing files and says how many. It never deletes a file,
and column rows or an empty definition never touch an existing one. To refresh changed bodies,
pull the definitions again (`spider reverse <the seed's SeedRefs csv> stage/` re-stages every
referencer of the seed, `spider seed <name> stage/` one object) and absorb the batch with
`--replace`. No command re-stages every name already in the corpus; say so if the user asks for a
full refresh. Never pass `--replace` unasked: the files may be edited by hand.

A table built from column rows is a **stand-in** and is disposable: its first line is
`-- built by sql-spider from the column catalog: a stand-in, not the object's own definition`, a
real definition for that name replaces the file without `--replace`, and edits to it are lost.
If the user wants to keep an edited one, they delete that first line; the file is then theirs.
`round` exits 2 while any definition is stale, even when it also staged pulls: run the staged
batch as usual, and tell the user which names are stale.

What "closed around the seed" covers: the seed, everything that references it one level out (code
and tables with a foreign key to it), and everything any of those depend on, all the way down. It
does not cover code that only touches the seed's neighbours; seed again from a neighbour to widen.

One scope note: node identity is database-scoped bare names (schema prefixes are dropped), so one
spider run maps ONE database. A table in another database (`otherdb.dbo.orders`) appears as a node
of kind `external` and is never pulled. If the user's question spans databases, run the loop once
per database, use the `external` nodes of the first graph as the seeds for the next scan, then
merge the resulting `graph.json` files on node id (`graphify merge-graphs`, or a small json union).
You can drive that whole sequence yourself; it needs no new tooling.

Not every object closes by edges. A genuinely standalone object (an app-only function, a
version/archive table referenced only from outside the database) has nothing to connect it, and
the audit cannot tell that apart from a gap: it lists the isolated names, says FAIL and exits
non-zero either way. Telling them apart is your job. Look at each listed name: if the database
truly has nothing that reads it, report it to the user as standalone, with that reason, and treat
the audit's FAIL as explained rather than as work left to do.

## Step 6: view it, and (optional) hand off to graphify

You already have a viewer, no install needed: `spider viz <graph.json>` writes a self-contained
interactive HTML (force-directed, draggable, colored by kind). Open it in any browser. For most
uses that is all you need.

**If graphify is installed, offer to hand the closed graph to it.** graphify
(https://github.com/safishamsi/graphify) turns a graph into a queryable knowledge graph with
community detection and `query` / `path` / `explain`. As an agent, check whether it is available (a
`graphify` command on PATH, a `graphify` skill, or an existing `graphify-out/` in the project), and
if so, ask the user whether to also emit the graphify view and hand it over. If it is NOT
available, offer to install it, and if the user says yes, install **both pieces**, the binary and
the skill (`uv tool install graphifyy`, then `graphify install --platform <your harness>`). The
second command is what makes graphify discoverable in future sessions; installing only the binary
is the most common miss.

**Use `--graphify`, do not copy the native `graph.json` into graphify.** The native graph is a
directed multigraph; handed to graphify raw it gets under-read. The `--graphify` flag writes a
separate, graphify-shaped file and leaves the native `graph.json` untouched:

```sh
spider extract corpus/ --graphify     # writes native graph.json AND graphify-out/graph.json
graphify cluster-only corpus/          # cluster + report   (or just /graphify)
```

Two things worth knowing, both learned on a real run:

- **Relation vocab (default keeps ours).** The projection keeps sql-spider's own relations by
  default (`fk` / `references` / `writes` / `calls` / `join_key`). graphify ingests them fine, and
  the read-vs-write split is the most useful signal for "what actually updates this table." Add
  `--graphify-standard` to collapse onto graphify's blessed enum instead (`references` / `calls` /
  `shares_data_with`), which is handy when you are merging many databases and want one uniform vocab.
- **Asking how a table is used.** Reach for graphify `explain X`, not `query X`. A referenced table
  is a sink (edges point inward), so `query` (an outward walk) returns just the table itself, while
  `explain` shows the inbound edges that answer the question.
- **Name the communities.** Clustering yields placeholder labels ("Community 7"), and a graph with
  50+ unnamed clusters is unreadable to the human you hand it to. You can almost always infer a
  real name from the members: the dominant table-name prefixes, the hub objects, and what the
  procs in the cluster actually do (billing, dispatch, pay rating, auditing). After `cluster-only`,
  read each community's member list and rename it to a short domain-true label (edit the community
  labels in graphify's `graph.json` / report). Ten minutes of naming is the difference between a
  graph the owner can navigate and one only you can. Offer it; the human will say yes.

In our own use we mapped a billing subsystem to a closed graph and answered "what depends on this"
straight from it, opening only the one procedure the graph pointed at. graphify's own docs cover the
rest of what the knowledge graph buys you. If graphify is not installed, skip all this; `viz` already
shows the graph, and sql-spider's job is done once it is closed.

## Guardrails

- **Read-only, always.** Every emitted query is a `select` with a no-lock / deadlock-victim /
  `set nocount on` safety preamble. Never edit one into a write. Never run `insert` / `update` /
  `delete` / `merge` / DDL through this skill. If you are composing anything other than a read, you
  are using the wrong tool.
- **Against production, pace it.** Do not auto-fire a flood of queries at a prod database. Run one
  reviewable round at a time, or hand the staged queries to the user / a DBA to run in batches.
  Auto-looping (`round` until closed) is only appropriate when the adapter can safely run unattended
  and the database owner is fine with it.
- **Both outputs are private by default.** The pulled *bodies* in `corpus/` are the target
  organization's internal logic. The graph is smaller but not harmless: `graph.json` and
  `graph.html` carry every table, view and procedure name and the shared column names. Keep both
  where the database owner keeps their own schema, and share either one only when the owner says
  so. If something must be shared, the graph gives away less than the bodies.

## Subcommands

| command | what it does |
|---|---|
| `extract <corpus-dir> [graph.json] [frontier.json] [--dialect tsql\|sqlite] [--graphify[=out.json]] [--graphify-standard]` | parse `*.sql` into a dependency graph + frontier + audits; `--graphify` also writes a graphify-format graph (`--graphify-standard` uses graphify's blessed relation vocab) |
| `seed <root-object> <outdir>` | cold-start pull queries for one root on an empty corpus (SQL Server) |
| `generate <frontier.json> <outdir>` | pull queries for everything still undefined in a frontier file (SQL Server) |
| `reverse <referencers.csv> <outdir> [--roots a b]` | pull module defs of objects that reference the roots (one reverse level) |
| `absorb <csv...> --corpus <dir> [--replace]` | fold pulled CSVs back into the corpus as `.sql`; an existing file is replaced only with `--replace` |
| `viz <graph.json> [out.html]` | render a graph to one standalone interactive HTML file |
| `round <corpus-dir> [--dialect ...]` | one reviewable spider pass: extract → graph + viz → stage the next queries (or report closure) |

`round` is the loop driver; the others are the pieces it composes (and that you call directly for a
cold start with `seed`, or a manual pass with `generate` / `reverse`).

## Dialects

`--dialect tsql` (default) parses with Microsoft ScriptDom (full T-SQL fidelity). `--dialect sqlite`
parses with SqlParserCS (which also covers MySQL / Postgres / others). Adding a dialect is one small
class implementing `IDialectExtractor` registered in `Extractor.Pick`; the engine is untouched.
See [README.md](README.md) for the full design and the worked Northwind / Chinook / AdventureWorks
examples.
