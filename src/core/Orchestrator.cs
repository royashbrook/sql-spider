using System.Text;
using System.Text.Json;

namespace SqlSpider;

// ---------------------------------------------------------------------------
// orchestrator: emit read-only pull queries (seed / generate / reverse) and
// absorb the CSVs that come back into the corpus as .sql.
//
// Bring-Your-Own-adapter contract: this code NEVER opens a database connection.
// It writes .sql files and prints an instruction to run them against your database
// (sqlcmd / Invoke-Sqlcmd / your own driver) and save each result as a CSV.
// ---------------------------------------------------------------------------
public static class Orchestrator
{
    // chunked module definitions: substring slices of sys.sql_modules.definition to dodge driver
    // char-limits (some drivers cap a single column at ~4000 chars; big legacy procs overflow it).
    const int Chunks = 200;     // 200 * 4000 = 800k chars of definition reassembled on absorb
    const int Chunk  = 4000;

    // boring read-only safety preamble: no locks, be the deadlock victim, quiet.
    const string Guard =
        "-- read-only: honor no locks, be the deadlock victim if needed\n" +
        "set transaction isolation level read uncommitted\n" +
        "set deadlock_priority -10\n" +
        "set nocount on\n\n";

    static string InList(IEnumerable<string> names) =>
        string.Join(", ", names.Where(n => !string.IsNullOrWhiteSpace(n)).Select(n => n.Trim().ToLowerInvariant())
            .Distinct().OrderBy(x => x).Select(n => "'" + n.Replace("'", "''") + "'"));

    // -------- SQL query templates (standard SQL Server system views) --------

    // full module text for procs/views/functions/triggers, chunked to dodge per-column truncation.
    static string QProcDefs(IEnumerable<string> procs)
    {
        var sb = new StringBuilder();
        for (int i = 0; i < Chunks; i++)
            sb.Append($"    , [d{i:D2}] = substring(m.definition, {i * Chunk + 1}, {Chunk})\n");
        return Guard + "select\n" +
            "      [object_name] = o.name\n" +
            "    , [object_type] = o.type_desc\n" +
            sb +
            "from\n" +
            "  sys.sql_modules m\n" +
            "  join sys.objects o on\n" +
            "    o.object_id = m.object_id\n" +
            "where\n" +
            $"  o.name in ({InList(procs)})\n" +
            "order by\n" +
            "  o.name\n";
    }

    static string QTableSchema(IEnumerable<string> tables) =>
        Guard + "select\n" +
        "      [table_name]  = c.table_name\n" +
        "    , [column_name] = c.column_name\n" +
        "    , [data_type]   = c.data_type\n" +
        "    , [max_length]  = c.character_maximum_length\n" +
        "    , [is_nullable] = c.is_nullable\n" +
        "    , [ordinal]     = c.ordinal_position\n" +
        "from\n" +
        "  information_schema.columns c\n" +
        "where\n" +
        $"  c.table_name in ({InList(tables)})\n" +
        "order by\n" +
        "  c.table_name, c.ordinal_position\n";

    // real declared FK edges touching in-scope tables (schemas are often FK-sparse, but pull what exists).
    // inbound = also the keys OTHER tables declare against these (their child tables). only the seed
    // asks for those: one level of "what points at the root". every later pull is outbound only, so
    // the spider follows what an object depends on instead of walking the whole database key by key.
    static string QFkEdges(IEnumerable<string> tables, bool inbound)
    {
        var list = InList(tables);
        return Guard + "select\n" +
            "      [fk_table]  = tp.name\n" +
            "    , [fk_column] = cp.name\n" +
            "    , [pk_table]  = tr.name\n" +
            "    , [pk_column] = cr.name\n" +
            "from\n" +
            "  sys.foreign_keys fk\n" +
            "  join sys.foreign_key_columns fkc on\n" +
            "    fkc.constraint_object_id = fk.object_id\n" +
            "  join sys.tables tp on\n" +
            "    tp.object_id = fk.parent_object_id\n" +
            "  join sys.columns cp on\n" +
            "    cp.object_id = fkc.parent_object_id\n" +
            "    and cp.column_id = fkc.parent_column_id\n" +
            "  join sys.tables tr on\n" +
            "    tr.object_id = fk.referenced_object_id\n" +
            "  join sys.columns cr on\n" +
            "    cr.object_id = fkc.referenced_object_id\n" +
            "    and cr.column_id = fkc.referenced_column_id\n" +
            "where\n" +
            $"  tp.name in ({list})\n" +
            (inbound ? $"  or tr.name in ({list})\n" : "") +
            "order by\n" +
            "  tp.name, cp.name\n";
    }

    // what code references the root objects -> how the spider "follows everything around" a root.
    // server-side dependency tracking; misses dynamic sql, but cheap + catches code we don't have at all.
    static string QReverseRoots(IEnumerable<string> roots) =>
        Guard + "select distinct\n" +
        "      [referencing]      = o.name\n" +
        "    , [referencing_type] = o.type_desc\n" +
        "    , [referenced]       = d.referenced_entity_name\n" +
        "from\n" +
        "  sys.sql_expression_dependencies d\n" +
        "  join sys.objects o on\n" +
        "    o.object_id = d.referencing_id\n" +
        "where\n" +
        $"  d.referenced_entity_name in ({InList(roots)})\n" +
        "order by\n" +
        "  d.referenced_entity_name, o.name\n";

    // object-existence probe: does this name exist, and is it a module (has a definition) or a table?
    static string QObjectExists(IEnumerable<string> names) =>
        Guard + "select\n" +
        "      [object_name] = o.name\n" +
        "    , [object_type] = o.type_desc\n" +
        "    , [has_module]  = case when m.object_id is null then 0 else 1 end\n" +
        "from\n" +
        "  sys.objects o\n" +
        "  left join sys.sql_modules m on\n" +
        "    m.object_id = o.object_id\n" +
        "where\n" +
        $"  o.name in ({InList(names)})\n" +
        "order by\n" +
        "  o.name\n";

    // every invocation stages ONE batch, and every file of it carries the same id. the id is a
    // timestamp that no file already in the folder starts with, so `<id>-*.sql` and `<id>-*.csv`
    // match this batch and nothing older. earlier batches stay on disk untouched; a bare `*.sql`
    // over a reused folder used to pick up every query of every earlier round and run it again.
    static string? _batch;
    static string Batch(string outdir)
    {
        if (_batch != null) return _batch;
        var t = DateTime.Now;
        while (Directory.Exists(outdir) && Directory.GetFiles(outdir, t.ToString("yyyyMMddHHmmss") + "-*").Length > 0) t = t.AddSeconds(1);
        return _batch = t.ToString("yyyyMMddHHmmss");
    }
    // the glob for the batch just staged in outdir: ext is "sql" (the queries) or "csv" (their results)
    public static string BatchPattern(string outdir, string ext) => Path.Combine(outdir, $"{Batch(outdir)}-*.{ext}");

    static void Emit(string outdir, string purpose, string sql, string note, List<string> written)
    {
        Directory.CreateDirectory(outdir);
        var path = Path.Combine(outdir, $"{Batch(outdir)}-{purpose}.sql");
        File.WriteAllText(path, sql);
        written.Add(path);
        Console.WriteLine($"  wrote {path}   ({note})");
    }

    static void RunInstruction(List<string> written, string outdir)
    {
        Console.WriteLine($"\nstaged {written.Count} query file{(written.Count == 1 ? "" : "s")} in this batch: {BatchPattern(outdir, "sql")}");
        Console.WriteLine("# next: run each of THOSE against your database, save the result as CSV next to it.");
        Console.WriteLine("# older files in the same folder belong to earlier batches: leave them, do not run them again.");
        Console.WriteLine("# use sqlcmd, Invoke-Sqlcmd, or your own read-only adapter -- the tool never connects itself.");
        Console.WriteLine("# example shape (adapt to your adapter):");
        foreach (var p in written)
        {
            var csv = Path.Combine(outdir, Path.GetFileNameWithoutExtension(p) + ".csv");
            Console.WriteLine($"#   <your-adapter>  --query {p}  --out {csv}");
        }
        Console.WriteLine("\n# then fold the CSVs back in:");
        Console.WriteLine($"#   sql-spider absorb {BatchPattern(outdir, "csv")} --corpus <corpus-dir>");
    }

    // objects are matched by bare name everywhere (the catalog queries compare o.name), so a root
    // typed as dbo.Orders or [dbo].[Order Details] has to lose its schema and brackets first --
    // otherwise the seed searches for an object literally named 'dbo.orders' and finds nothing.
    static string BareName(string s)
    {
        s = s.Trim();
        if (s.EndsWith(']') && s.LastIndexOf('[') >= 0) s = s[(s.LastIndexOf('[') + 1)..^1];
        else s = s[(s.LastIndexOf('.') + 1)..].Trim('"');
        return s.Trim().ToLowerInvariant();
    }

    // ----- seed: cold start from a single root on a fresh (empty) corpus -----
    public static int Seed(string[] args)
    {
        if (args.Length < 2) throw new CliError("usage: seed <root-object> <outdir>");
        var root = BareName(args[0]);
        if (root.Length == 0) throw new CliError($"seed: no object name in '{args[0]}'");
        var outdir = args[1];
        var roots = new[] { root };
        Console.WriteLine($"# COLD START, root '{root}' -> {outdir}\n");
        var written = new List<string>();
        Emit(outdir, "SeedDef",    QProcDefs(roots),       "root's own module def (proc/view/func)", written);
        Emit(outdir, "SeedSchema", QTableSchema(roots),    "root's schema (if a table)", written);
        Emit(outdir, "SeedFks",    QFkEdges(roots, true),  $"foreign keys from and to {root} (if a table)", written);
        Emit(outdir, "SeedRefs",   QReverseRoots(roots),   $"everything referencing {root}", written);
        RunInstruction(written, outdir);
        return 0;
    }

    // ----- pending: names the seed's pulls pointed at that the corpus does not define yet -----
    // absorb records the root's referencers in _referencers.json and parks foreign keys whose owning
    // table is not in the corpus in _fk_edges.json. neither is a parsed reference, so neither can
    // reach the frontier on its own; extract reads them here and lists them next to the frontier,
    // and generate/round pull them like any other undefined name. (they used to be written and never
    // read: seeding on a table gave a one-node corpus and a loop with nothing to pull.)
    public static List<string> Pending(string corpus, ICollection<string> defined)
    {
        var names = new SortedSet<string>(StringComparer.Ordinal);
        foreach (var n in LoadReferencers(corpus)) names.Add(n);
        foreach (var r in LoadFkPark(corpus))
        {
            var ft = (r.GetValueOrDefault("fk_table") ?? "").Trim().ToLowerInvariant();
            if (ft.Length > 0) names.Add(ft);
        }
        return names.Where(n => !defined.Contains(n)).ToList();
    }

    // a state file that does not parse is an error, never "nothing recorded". read as empty, a
    // half-written _referencers.json dropped every referencer and the run reported closure.
    static CliError BadState(string path, JsonException e) => new CliError(
        $"{path} is not readable ({e.Message.Split('\n')[0].Trim()}). It records what is still to pull, so nothing is assumed: " +
        "restore the file, or delete it and absorb the seed's CSVs again.");

    static string ReferencersPath(string corpus) => Path.Combine(corpus, "_referencers.json");
    static string UnresolvedPath(string corpus) => Path.Combine(corpus, "_unresolved.json");
    static string StalePath(string corpus) => Path.Combine(corpus, "_stale.json");

    public static List<string> LoadStale(string corpus)
    {
        var p = StalePath(corpus);
        if (!File.Exists(p)) return new();
        try { return JsonSerializer.Deserialize<List<string>>(File.ReadAllText(p)) ?? new(); }
        catch (JsonException e) { throw BadState(p, e); }
    }

    // the one line both absorb and extract print for it, so the condition reads the same everywhere
    public static string StaleLine(IReadOnlyCollection<string> names) =>
        $"stale: {names.Count} {(names.Count == 1 ? "definition differs" : "definitions differ")} from what was pulled; rerun absorb with --replace to take them: " +
        string.Join(", ", names.Take(20)) + (names.Count > 20 ? " ..." : "");

    // a CSV round trip can turn CRLF into LF or back. that is not a change. nothing else is ignored.
    static bool SameText(string a, string b) => a.Replace("\r\n", "\n").Replace('\r', '\n') == b.Replace("\r\n", "\n").Replace('\r', '\n');

    // the first line of every table absorb builds from column rows. it says the file is a stand-in,
    // not the object's own definition, and it is the ONLY kind of file a real definition may replace.
    const string Marker = "-- built by sql-spider from the column catalog: a stand-in, not the object's own definition";
    const string Placeholder = Marker + "\n" +
        "-- this file is generated. it is replaced when the object's real definition is pulled, and edits to it are lost.\n" +
        "-- to keep an edited version, delete the first line of this file: without it the file is treated as yours.\n";
    // the marker is the FIRST LINE and nothing else, compared exactly, with the line ending taken
    // off first: a checkout or an editor may turn LF into CRLF (or a lone CR), and a file that then
    // stopped being recognised was taken for a real definition.
    static bool IsPlaceholder(string file)
    {
        var text = File.ReadAllText(file);
        int end = text.IndexOfAny(new[] { '\r', '\n' });
        return string.Equals(end < 0 ? text : text[..end], Marker, StringComparison.Ordinal);
    }

    public static List<string> LoadUnresolved(string corpus)
    {
        var p = UnresolvedPath(corpus);
        if (!File.Exists(p)) return new();
        try { return JsonSerializer.Deserialize<List<string>>(File.ReadAllText(p)) ?? new(); }
        catch (JsonException e) { throw BadState(p, e); }
    }

    static List<string> LoadReferencers(string corpus)
    {
        var p = ReferencersPath(corpus);
        if (!File.Exists(p)) return new();
        try { return JsonSerializer.Deserialize<List<string>>(File.ReadAllText(p)) ?? new(); }
        catch (JsonException e) { throw BadState(p, e); }
    }

    // ----- generate: forward pull for the current frontier -----
    public static int Generate(string[] args)
    {
        if (args.Length < 2) throw new CliError("usage: generate <frontier.json> <outdir>");
        var frontierPath = args[0];
        var outdir = args[1];
        if (!File.Exists(frontierPath)) throw new CliError($"frontier file not found: {frontierPath}");
        using var doc = JsonDocument.Parse(File.ReadAllText(frontierPath));
        var root = doc.RootElement;
        var procs   = ReadStringArray(root, "frontier_procs");
        var tables  = ReadStringArray(root, "frontier_tables");
        var pending = ReadStringArray(root, "frontier_pending");

        Console.WriteLine($"# frontier pull -> {outdir}  ({procs.Count} procs, {tables.Count} tables, {pending.Count} pending from the seed)\n");
        if (procs.Count == 0 && tables.Count == 0 && pending.Count == 0)
        {
            Console.WriteLine("  frontier is empty -- nothing to pull. If the graph is also a single component, you're closed.");
            return 0;
        }
        // an undefined name's kind is a guess until its definition arrives: anything read in a FROM
        // looks like a table, but it may be a view, and a referencer may be a view, a proc or a table.
        // so ask the module catalog about every name, and the table catalogs about every name that
        // could be a table. a view asked only for its columns used to come back as a fake table.
        var modules = procs.Concat(tables).Concat(pending).Distinct().ToList();
        var tablish = tables.Concat(pending).Distinct().ToList();
        var written = new List<string>();
        Emit(outdir, "ProcDefs", QProcDefs(modules), $"{modules.Count} names: procs, functions, views, triggers", written);
        if (tablish.Count > 0) Emit(outdir, "TableSchema", QTableSchema(tablish),    $"{tablish.Count} names: columns", written);
        if (tablish.Count > 0) Emit(outdir, "FkEdges",     QFkEdges(tablish, false), "their declared fks", written);
        RunInstruction(written, outdir);
        return 0;
    }

    // ----- reverse: pull defs of objects that reference the given roots (1 level) -----
    public static int Reverse(string[] args)
    {
        if (args.Length < 2) throw new CliError("usage: reverse <referencers.csv> <outdir> [--roots a b ...]");
        var csvPath = args[0];
        var outdir = args[1];
        var roots = new HashSet<string>();
        int max = 0;
        for (int i = 2; i < args.Length; i++)
        {
            if (args[i] == "--roots") { while (i + 1 < args.Length && !args[i + 1].StartsWith("--")) roots.Add(args[++i].Trim().ToLowerInvariant()); }
            else if (args[i] == "--max" && i + 1 < args.Length) int.TryParse(args[++i], out max);
        }
        if (!File.Exists(csvPath)) throw new CliError($"referencers csv not found: {csvPath}");

        var refs = new SortedSet<string>();
        foreach (var r in Csv.Read(csvPath))
        {
            var referenced = (r.GetValueOrDefault("referenced") ?? "").Trim().ToLowerInvariant();   // sqlcmd right-pads; untrimmed values silently empty the sweep
            if (roots.Count == 0 || roots.Contains(referenced))
            {
                var name = (r.GetValueOrDefault("referencing") ?? "").Trim().ToLowerInvariant();
                if (name.Length > 0) refs.Add(name);
            }
        }
        var list = refs.ToList();
        if (max > 0 && list.Count > max) list = list.Take(max).ToList();
        Console.WriteLine($"reverse sweep (1 level): {list.Count} objects referencing {(roots.Count > 0 ? string.Join(",", roots) : "all roots")}");
        if (list.Count == 0) { Console.WriteLine("  nothing to pull."); return 0; }
        var written = new List<string>();
        Emit(outdir, "RevDefs", QProcDefs(list), $"{list.Count} referencer module defs", written);
        RunInstruction(written, outdir);
        return 0;
    }

    // ----- absorb: fold pulled CSVs back into the corpus as .sql -----
    public static int Absorb(string[] args)
    {
        string? corpus = null;
        bool replace = false;   // --replace: a pulled definition that differs from the file on disk takes its place
        var csvs = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--corpus" && i + 1 < args.Length) corpus = args[++i];
            else if (args[i] == "--replace") replace = true;
            else csvs.Add(args[i]);
        }
        if (corpus == null) throw new CliError("usage: absorb <csv> [csv ...] --corpus <dir> [--replace]");
        if (csvs.Count == 0) throw new CliError("absorb: no CSV files given");
        Directory.CreateDirectory(corpus);

        // FK parking lot: pulled FK edges wait here until their owning table has a .sql file in the
        // corpus, then materialize as `alter table ... add foreign key` DDL appended to that file --
        // so the normal extract FK parsing picks them up and FK-only rings actually close. (the old
        // behavior wrote a sidecar json that NOTHING read; the loop silently declared closure early.)
        var fkParked = LoadFkPark(corpus);
        // names the module catalog knows (a view, proc, function or trigger) whose text came back
        // empty. they stay here until a real body arrives, and nothing else may stand in for them.
        var unresolved = new SortedSet<string>(LoadUnresolved(corpus), StringComparer.Ordinal);
        // names whose file on disk differs from the definition a pull brought back and was left
        // alone. the corpus is out of date for them until absorb is run again with --replace.
        var stale = new SortedSet<string>(LoadStale(corpus), StringComparer.Ordinal);
        int replaced = 0;

        // windows shells don't expand globs for native exes, so  arrives as a
        // literal string; expand it in-process so the documented command works everywhere.
        var expanded = new List<string>();
        foreach (var path in csvs)
        {
            if (path.Contains('*') || path.Contains('?'))
            {
                var dir = Path.GetDirectoryName(path);
                if (string.IsNullOrEmpty(dir)) dir = ".";
                var matches = Directory.Exists(dir) ? Directory.GetFiles(dir, Path.GetFileName(path)) : Array.Empty<string>();
                if (matches.Length == 0) Console.WriteLine($"  {path}: no files match");
                expanded.AddRange(matches.OrderBy(x => x));
            }
            else expanded.Add(path);
        }

        int wrote = 0, noted = 0;   // noted = rows recorded for a later round (parked keys, referencers, empty definitions)
        // read every CSV first, then take the module definitions BEFORE anything else. what the
        // module catalog says about a name (it is a view, and here is its text, or its text was
        // withheld) has to be known before the column rows are looked at, whatever order the files
        // were given in. that way a table is never made up for such a name and nothing ever has to
        // be taken back: absorb deletes no file, and rewrites only its own placeholder tables.
        var loaded = new List<(string path, List<Dictionary<string, string>> rows, HashSet<string> hdr)>();
        foreach (var path in expanded)
        {
            if (!File.Exists(path)) { Console.WriteLine($"  {path}: not found"); continue; }
            if (new FileInfo(path).Length == 0) { Console.WriteLine($"  {path}: empty (no rows)"); continue; }
            var csvRows = Csv.Read(path);
            if (csvRows.Count == 0) { Console.WriteLine($"  {path}: no rows"); continue; }
            loaded.Add((path, csvRows, new HashSet<string>(csvRows[0].Keys)));
        }
        static bool IsModules(HashSet<string> h) => h.Contains("object_name") && h.Any(k => k.StartsWith("d0"));
        foreach (var (path, rows, hdr) in loaded.OrderBy(l => IsModules(l.hdr) ? 0 : 1))
        {

            if (IsModules(hdr))   // chunked module defs
            {
                int n = 0;
                var blank = new List<string>(); var heldBlank = new List<string>(); var keptOver = new List<string>(); var swapped = new List<string>();
                foreach (var r in rows)
                {
                    var name = (r.GetValueOrDefault("object_name") ?? "").Trim().ToLowerInvariant();
                    if (name.Length == 0) continue;
                    var sb = new StringBuilder();
                    for (int i = 0; i < Chunks; i++) sb.Append(r.GetValueOrDefault($"d{i:D2}") ?? "");
                    var body = sb.ToString();
                    var file = Path.Combine(corpus, SafeName(name) + ".sql");
                    bool held = File.Exists(file) && !IsPlaceholder(file);   // a definition absorb did not make up
                    if (body.Trim().Length == 0)
                    {
                        noted++;
                        // unresolved means: known to be a module, and NO real body for it here. a
                        // definition already in the folder is a real body, so the name is not listed.
                        if (held) { heldBlank.Add(name); continue; }
                        blank.Add(name); unresolved.Add(name);
                        continue;
                    }
                    unresolved.Remove(name);
                    if (held)
                    {
                        noted++;
                        // same text (line endings aside): nothing to do and nothing to say.
                        if (SameText(File.ReadAllText(file), body)) { stale.Remove(name); continue; }
                        // different text: the file may be edited by hand, so it is only replaced
                        // when asked to. left alone, the name is stale and the run is not clean.
                        if (!replace) { keptOver.Add(name); stale.Add(name); continue; }
                        File.WriteAllText(file, body);
                        swapped.Add(name); stale.Remove(name); replaced++;
                        continue;
                    }
                    File.WriteAllText(file, body);
                    stale.Remove(name);   // a body written for the name, by any path, is what was pulled
                    wrote++; n++;
                }
                Console.WriteLine($"  {path}: absorbed {n} module definitions");
                // a row with a name and no text is not "nothing to do": the object exists and its
                // definition was withheld. say which, so it is not mistaken for a finished pull.
                if (blank.Count > 0)
                    Console.WriteLine($"  {path}: {blank.Count} came back with an EMPTY definition, left UNRESOLVED: {string.Join(", ", blank)}" +
                        "  (encrypted module, or the login cannot read definitions: it needs VIEW DEFINITION)");
                if (heldBlank.Count > 0)
                    Console.WriteLine($"  {path}: {heldBlank.Count} came back with an EMPTY definition but already have one in {corpus}, left as they are: {string.Join(", ", heldBlank)}");
                if (keptOver.Count > 0)
                    Console.WriteLine($"  {path}: {keptOver.Count} differ from the file already there, left alone: {string.Join(", ", keptOver)}");
                if (swapped.Count > 0)
                    Console.WriteLine($"  {path}: replaced {swapped.Count} definitions that differed: {string.Join(", ", swapped)}");
            }
            else if (hdr.Contains("table_name") && hdr.Contains("column_name"))    // table schema -> synth create table
            {
                var tbls = new Dictionary<string, List<Dictionary<string, string>>>();
                foreach (var r in rows)
                {
                    var t = (r.GetValueOrDefault("table_name") ?? "").Trim().ToLowerInvariant();
                    if (t.Length == 0) continue;
                    (tbls.TryGetValue(t, out var l) ? l : tbls[t] = new()).Add(r);
                }
                int synthesized = 0;
                foreach (var (t, crows) in tbls)
                {
                    // the column catalog lists a VIEW's columns too. if the corpus already holds
                    // this object's real definition, keep it: a synthesized `create table` written
                    // over a view threw away everything the view reads.
                    if (unresolved.Contains(t))
                    {
                        Console.WriteLine($"  {path}: {t} is a module whose definition came back empty; its columns are not used to invent a table");
                        continue;
                    }
                    var existing = Path.Combine(corpus, SafeName(t) + ".sql");
                    if (File.Exists(existing))
                    {
                        Console.WriteLine($"  {path}: {t} already has a definition in {corpus}; its columns do not replace it");
                        continue;
                    }
                    synthesized++;
                    crows.Sort((a, b) => Ord(a).CompareTo(Ord(b)));
                    var cols = new List<string>();
                    foreach (var r in crows)
                    {
                        var dt = (r.GetValueOrDefault("data_type") ?? "varchar").Trim().ToLowerInvariant();
                        var ml = (r.GetValueOrDefault("max_length") ?? "").Trim();
                        if (ml == "-1") ml = "max";   // information_schema reports (n)varchar(max) as -1; nvarchar(-1) is unparseable
                        if (ml.Length > 0 && (dt is "varchar" or "nvarchar" or "char" or "nchar")) dt = $"{dt}({ml})";
                        var nullable = (r.GetValueOrDefault("is_nullable") ?? "").Trim().ToUpperInvariant();
                        var nn = (nullable is "YES" or "TRUE" or "1") ? "" : " not null";
                        var cn = (r.GetValueOrDefault("column_name") ?? "").Trim().ToLowerInvariant();
                        // bracket identifiers: reserved-word or space-containing names ('order', 'my col')
                        // otherwise synthesize unparseable DDL and the table livelocks on the frontier
                        cols.Add($"    , [{cn}] {dt}{nn}");
                    }
                    // first column has no leading comma
                    var body = Placeholder + $"create table [{t}] (\n      " + (cols.Count > 0 ? string.Join("\n", cols)[6..] : "") + "\n)\n";
                    File.WriteAllText(Path.Combine(corpus, SafeName(t) + ".sql"), body);
                    wrote++;
                }
                Console.WriteLine($"  {path}: absorbed schema for {synthesized} tables");
            }
            else if (hdr.Contains("fk_table"))                                     // fk edges -> park, then materialize as DDL
            {
                foreach (var r in rows) fkParked.Add(r);
                noted += rows.Count;
                Console.WriteLine($"  {path}: collected {rows.Count} fk edges (materialized as alter-table DDL below)");
            }
            else if (hdr.Contains("referencing"))                                  // reverse roots -> proc list to pull next
            {
                var names = new SortedSet<string>(rows.Select(r => (r.GetValueOrDefault("referencing") ?? "").Trim().ToLowerInvariant()).Where(s => s.Length > 0), StringComparer.Ordinal);
                foreach (var n in LoadReferencers(corpus)) names.Add(n);   // a second seed adds to the list, it does not replace it
                File.WriteAllText(ReferencersPath(corpus), JsonSerializer.Serialize(names, new JsonSerializerOptions { WriteIndented = true }));
                Console.WriteLine($"  {path}: {names.Count} root referencers (-> _referencers.json; the next round pulls the ones the corpus does not have)");
                noted += names.Count;
            }
            else
            {
                Console.WriteLine($"  {path}: UNRECOGNIZED header [{string.Join(", ", hdr.OrderBy(x => x))}]");
            }
        }
        int fks = MaterializeFks(corpus, fkParked);
        if (unresolved.Count > 0) File.WriteAllText(UnresolvedPath(corpus), JsonSerializer.Serialize(unresolved, new JsonSerializerOptions { WriteIndented = true }));
        else if (File.Exists(UnresolvedPath(corpus))) File.Delete(UnresolvedPath(corpus));
        if (stale.Count > 0) File.WriteAllText(StalePath(corpus), JsonSerializer.Serialize(stale, new JsonSerializerOptions { WriteIndented = true }));
        else if (File.Exists(StalePath(corpus))) File.Delete(StalePath(corpus));
        Console.WriteLine($"absorbed -> {wrote} new .sql files in {corpus}, {replaced} replaced, {fks} foreign keys added to tables already there");
        // a pull that brings back only foreign keys, or only names to pull next, did its job.
        if (wrote == 0 && fks == 0 && noted == 0) { Console.Error.WriteLine("absorb: nothing absorbed -- check the CSV paths/contents"); return 1; }
        // files left alone although the database has different text: not an error, not clean either.
        // same exit code and the same line extract uses, so a stale corpus cannot pass as done.
        if (stale.Count > 0) { Console.WriteLine("exit 2 (a verdict, not a crash): " + StaleLine(stale)); return 2; }
        return 0;
    }

    // ----- FK materialization: parked fk rows -> alter-table DDL in the owning table's .sql -----
    static string FkParkPath(string corpus) => Path.Combine(corpus, "_fk_edges.json");

    static List<Dictionary<string, string>> LoadFkPark(string corpus)
    {
        var p = FkParkPath(corpus);
        if (!File.Exists(p)) return new();
        try
        {
            return JsonSerializer.Deserialize<List<Dictionary<string, string>>>(File.ReadAllText(p)) ?? new();
        }
        catch (JsonException e) { throw BadState(p, e); }
    }

    static int MaterializeFks(string corpus, List<Dictionary<string, string>> parked)
    {
        var still = new List<Dictionary<string, string>>();
        int made = 0;
        foreach (var r in parked)
        {
            var ft = (r.GetValueOrDefault("fk_table") ?? "").Trim().ToLowerInvariant();
            var fc = (r.GetValueOrDefault("fk_column") ?? "").Trim().ToLowerInvariant();
            var pt = (r.GetValueOrDefault("pk_table") ?? "").Trim().ToLowerInvariant();
            var pc = (r.GetValueOrDefault("pk_column") ?? "").Trim().ToLowerInvariant();
            if (ft.Length == 0 || fc.Length == 0 || pt.Length == 0 || pc.Length == 0) continue;
            var file = Path.Combine(corpus, SafeName(ft) + ".sql");
            if (!File.Exists(file)) { still.Add(r); continue; }   // table not pulled yet; park for a later absorb
            var stmt = $"alter table [{ft}] add foreign key ([{fc}]) references [{pt}] ([{pc}]);";
            var cur = File.ReadAllText(file);
            if (!cur.Contains(stmt)) { File.AppendAllText(file, (cur.EndsWith("\n") ? "" : "\n") + stmt + "\n"); made++; }
        }
        if (made > 0) Console.WriteLine($"  materialized {made} fk constraints into corpus DDL");
        var park = FkParkPath(corpus);
        if (still.Count > 0)
        {
            File.WriteAllText(park, JsonSerializer.Serialize(still));
            Console.WriteLine($"  {still.Count} fk edges parked (owning tables not in the corpus yet -> {Path.GetFileName(park)})");
        }
        else if (File.Exists(park)) File.Delete(park);
        return made;
    }

    static int Ord(Dictionary<string, string> r) => int.TryParse(r.GetValueOrDefault("ordinal"), out var n) ? n : 0;
    static string SafeName(string name) => string.Concat(name.Select(c => char.IsLetterOrDigit(c) || c is '_' or '-' ? c : '_'));

    static List<string> ReadStringArray(JsonElement root, string prop)
    {
        var list = new List<string>();
        if (root.TryGetProperty(prop, out var arr) && arr.ValueKind == JsonValueKind.Array)
            foreach (var e in arr.EnumerateArray())
                if (e.ValueKind == JsonValueKind.String) list.Add(e.GetString()!);
        return list;
    }
}
