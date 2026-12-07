#!/usr/bin/env node
/**
 * pearls — an agent-friendly CLI wrapper around the pearls extension
 * (`extensions/pearls.ts`, seeded from Armin Ronacher's `todos.ts` and
 * since made our own).
 *
 * The CLI is deliberately agent-agnostic: any tool that can run a shell
 * command (Claude Code, Cursor, Aider, Codex, a plain bash agent, a human)
 * can manage todos through pearls. If Pi happens to be running too, its
 * `/pearls` UI operates on the same files, but pearls does not depend on
 * Pi being present at runtime.
 *
 * Storage is handled entirely by `extensions/pearls.ts`: both sides read
 * and write the same `pearls/<id>.md` files — in either metadata
 * YAML front matter format — honour PEARLS_DIR, respect lock
 * files, and share a settings.json.
 *
 * Every operation here is implemented by calling a function that already
 * exists in the extension — no business logic is reimplemented. The CLI
 * only parses args, constructs a stub ExtensionContext, and formats
 * output.
 */
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import process from "node:process";

import {
	appendTodoBody,
	archiveClosedTodos,
	claimTodoAssignment,
	clearAssignmentIfClosed,
	compareTodosForList,
	deleteTodo,
	ensureTodoExists,
	ensureTodosDir,
	filterTodos,
	formatTodoId,
	formatTodoList,
	generateTodoId,
	getTodoArchiveDir,
	getTodoPath,
	getTodosDir,
	hasPiTodoPathDeprecation,
	listTodos,
	newTodoPath,
	readTodoSettings,
	releaseTodoAssignment,
	renameTodoFile,
	serializeTodoForAgent,
	serializeTodoListForAgent,
	slugifyTodo,
	splitTodosByAssignment,
	updateTodoStatus,
	validatePriority,
	validateTodoId,
	withTodoLock,
	writeTodoFile,
	type ArchiveClosedTodosResult,
	type TodoFrontMatter,
	type TodoRecord,
} from "./pearls-wrapper.js";
import { migrateTodoFilenames } from "./migrate-filenames.js";
import { migrateTodoDir } from "./migrate-dir.js";
import { migrateTodoLayout } from "./migrate-layout.js";
import { ZSH_COMPLETION } from "./completions.js";
import { endOutput, initPager, out, pagerActive } from "./output.js";
import {
	colorEnabled,
	colorPearlId,
	colorPriorityTag,
	colorPriorityValue,
	colorizeListOutput,
	dim,
	isClosedStatus,
} from "./colorize.js";

// ---------------------------------------------------------------------------
// Stub ExtensionContext
// ---------------------------------------------------------------------------

/**
 * Build a minimal ExtensionContext-compatible object for todo.ts.
 *
 * todo.ts touches only: ctx.cwd, ctx.hasUI, ctx.sessionManager.getSessionId(),
 * ctx.sessionManager.getSessionFile(), and ctx.ui.confirm() (only when
 * hasUI=true). We set hasUI=false so ui is never used.
 */
function makeCtx(opts: { cwd: string; sessionId: string }) {
	const sessionFile = `${opts.sessionId}.json`;
	return {
		cwd: opts.cwd,
		hasUI: false,
		sessionManager: {
			getSessionId: () => opts.sessionId,
			getSessionFile: () => sessionFile,
		},
		// ui is intentionally absent; hasUI=false guarantees it isn't called.
	};
}

function defaultSessionId(): string {
	const envSession =
		process.env.PEARLS_SESSION || process.env.PI_SESSION_ID;
	if (envSession && envSession.trim()) return envSession.trim();
	const user = os.userInfo().username || "user";
	const host = os.hostname().split(".")[0] || "host";
	return `cli:${user}@${host}`;
}

// ---------------------------------------------------------------------------
// Argument parsing (tiny hand-rolled parser; no extra deps)
// ---------------------------------------------------------------------------

interface ParsedArgs {
	command: string | undefined;
	positional: string[];
	flags: Record<string, string | boolean>;
}

const KNOWN_STRING_FLAGS = new Set([
	"pearls-dir",
	"todo-dir", // deprecated alias for --pearls-dir
	"session",
	"title",
	"status",
	"tag",
	"body",
	"body-file",
	"id",
	"search",
	"format",
	"priority",
	"parent",
	"fuzzy",
	"child-of",
	"type",
	"slug",
	"to",
	"days",
]);

// Short flags that take a value, mapped to their long-form key.
const SHORT_VALUE_FLAGS: Record<string, string> = {
	f: "fuzzy",
	p: "priority",
	c: "child-of",
};

import { VERSION } from "./version.js";

const KNOWN_BOOL_FLAGS = new Set([
	"json",
	"all",
	"force",
	"closed",
	"help",
	"version",
	"stdin-body",
	"interactive",
	"quiet",
	"no-gc", // deprecated no-op: automatic archiving was removed
	"dry-run",
	"archived",
	"color",
	"no-color",
]);

function parseArgs(argv: string[]): ParsedArgs {
	const positional: string[] = [];
	const flags: Record<string, string | boolean> = {};
	let command: string | undefined;
	const multi: Record<string, string[]> = {};

	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i]!;
		if (arg === "--") {
			positional.push(...argv.slice(i + 1));
			break;
		}
		if (arg.startsWith("--")) {
			const eq = arg.indexOf("=");
			const key = (eq === -1 ? arg.slice(2) : arg.slice(2, eq)).trim();
			let value: string | boolean;
			if (eq !== -1) {
				value = arg.slice(eq + 1);
			} else if (KNOWN_BOOL_FLAGS.has(key)) {
				value = true;
			} else if (KNOWN_STRING_FLAGS.has(key)) {
				const next = argv[i + 1];
				if (next === undefined || next.startsWith("--")) {
					throw new CliError(`--${key} requires a value`);
				}
				value = next;
				i += 1;
			} else {
				// Unknown flag — treat boolean if followed by another flag/end,
				// else string. Be permissive rather than fail on typos early.
				const next = argv[i + 1];
				if (next === undefined || next.startsWith("--")) {
					value = true;
				} else {
					value = next;
					i += 1;
				}
			}
			if (key === "tag") {
				if (typeof value !== "string") {
					throw new CliError("--tag requires a string value");
				}
				(multi.tag ??= []).push(value);
			} else {
				flags[key] = value;
			}
		} else if (arg.startsWith("-") && arg.length > 1) {
			// short flags: -h/-q/-i (boolean), -f/-p/-c (take a value).
			const short = arg.slice(1);
			if (short === "h") flags.help = true;
			else if (short === "q") flags.quiet = true;
			else if (short === "i") flags.interactive = true;
			else if (SHORT_VALUE_FLAGS[short]) {
				const longKey = SHORT_VALUE_FLAGS[short];
				const next = argv[i + 1];
				if (next === undefined || next.startsWith("--")) {
					throw new CliError(`-${short} requires a value`);
				}
				flags[longKey] = next;
				i += 1;
			} else throw new CliError(`Unknown short flag: ${arg}`);
		} else if (command === undefined) {
			command = arg;
		} else {
			positional.push(arg);
		}
	}

	if (multi.tag) flags.tag = multi.tag.join("\n"); // sentinel join; we split later

	return { command, positional, flags };
}

function getTags(flags: Record<string, string | boolean>): string[] | undefined {
	const v = flags.tag;
	if (v === undefined) return undefined;
	if (typeof v !== "string") return [];
	return v.split("\n").map((t) => t.trim()).filter(Boolean);
}

/**
 * Keep only todos carrying every requested tag (AND semantics). Used by
 * list / list-all / memories, whose --tag flag filters instead of writing.
 */
function filterByTags(
	todos: TodoFrontMatter[],
	tags: string[] | undefined,
): TodoFrontMatter[] {
	if (!tags || tags.length === 0) return todos;
	return todos.filter((t) => tags.every((tag) => (t.tags ?? []).includes(tag)));
}

function getPriority(
	flags: Record<string, string | boolean>,
): number | undefined {
	const v = flags.priority;
	if (v === undefined) return undefined;
	if (typeof v !== "string") {
		throw new CliError("--priority requires an integer 0-4");
	}
	const trimmed = v.trim();
	if (!trimmed) return undefined;
	const n = Number(trimmed);
	const err = validatePriority(n);
	if (err) throw new CliError(err);
	return n;
}

function getParent(
	flags: Record<string, string | boolean>,
): string | undefined | null {
	const v = flags.parent;
	if (v === undefined) return undefined;
	if (typeof v !== "string") {
		throw new CliError("--parent requires a T<hex> id");
	}
	const trimmed = v.trim();
	if (!trimmed) return null;
	const validated = validateTodoId(trimmed);
	if ("error" in validated) {
		throw new CliError(`--parent: ${validated.error}`);
	}
	return validated.id;
}

async function readBody(flags: Record<string, string | boolean>): Promise<string | undefined> {
	if (flags["body-file"]) {
		return await fs.readFile(String(flags["body-file"]), "utf8");
	}
	if (flags["stdin-body"]) {
		return await readStdin();
	}
	if (typeof flags.body === "string") return flags.body;
	return undefined;
}

async function readStdin(): Promise<string> {
	return await new Promise<string>((resolve, reject) => {
		let data = "";
		process.stdin.setEncoding("utf8");
		process.stdin.on("data", (chunk) => (data += chunk));
		process.stdin.on("end", () => resolve(data));
		process.stdin.on("error", reject);
	});
}

class CliError extends Error {}

// ---------------------------------------------------------------------------
// Output helpers
// ---------------------------------------------------------------------------

function printJsonList(todos: TodoFrontMatter[]): void {
	process.stdout.write(serializeTodoListForAgent(todos) + "\n");
}

function printJsonTodo(todo: TodoRecord): void {
	process.stdout.write(serializeTodoForAgent(todo) + "\n");
}

function printHumanList(
	run: RunContext,
	todos: TodoFrontMatter[],
	allTodos?: TodoFrontMatter[],
	opts?: { includeClosed?: boolean },
): void {
	const text = formatTodoList(todos, allTodos, opts);
	// Colors only when stdout is a terminal (or forced), so piped output —
	// the bytes agents parse — is identical to the plain formatter.
	const rendered = run.color
		? colorizeListOutput(text, {
				currentSessionId: run.ctx.sessionManager.getSessionId(),
			})
		: text;
	out(rendered + "\n");
}

function printHumanTodo(run: RunContext, todo: TodoRecord): void {
	const id = formatTodoId(todo.id, todo.type);
	const title = todo.title || "(untitled)";
	const tagText = todo.tags.length ? ` [${todo.tags.join(", ")}]` : "";
	const assignText = todo.assigned_to_session
		? ` (assigned: ${todo.assigned_to_session})`
		: "";
	const status = todo.status || "open";
	const closed = isClosedStatus(status);

	if (run.color) {
		// Same palette as the list: yellow id, dim metadata, closed muted.
		const assignColor =
				todo.assigned_to_session === run.ctx.sessionManager.getSessionId()
				? "32"
				: "2";
		const assign = todo.assigned_to_session ? `\x1b[${assignColor}m${assignText}\x1b[0m` : "";
		out(
				`${colorPearlId(id, closed)} ${closed ? dim(title) : title}${dim(tagText)}${assign}\n`,
		);
	} else {
		out(`${id} ${title}${tagText}${assignText}\n`);
	}
	out(`status: ${run.color && closed ? dim(status) : status}\n`);
	const pri = todo.priority !== undefined ? String(todo.priority) : "?";
	out(
		`priority: ${run.color ? colorPriorityValue(todo.priority, closed) : pri}\n`,
	);
	if (todo.parent) {
		const parent = formatTodoId(todo.parent);
		out(`parent: ${run.color ? colorPearlId(parent) : parent}\n`);
	}
	if (todo.created_at) {
		out(`created: ${todo.created_at}\n`);
	}
	if (todo.body && todo.body.trim()) {
		out("\n" + todo.body.trimEnd() + "\n");
	}
}

function fail(msg: string, code = 1): never {
	process.stderr.write(`pearls: ${msg}\n`);
	process.exit(code);
}

// ---------------------------------------------------------------------------
// Help
// ---------------------------------------------------------------------------

const HELP = `pearls — agent-friendly todos (compatible with Pi's todo extension)

USAGE
  pearls [global-flags] <command> [flags] [args]
  pearls                      # with no command, same as 'pearls list'
  pearls help                 # full command reference

GLOBAL FLAGS
  --pearls-dir <path>    Override the todos directory (default: walk up from
                         cwd looking for pearls — legacy .pi/pearls and
                         .pi/todos are still found — or $PEARLS_DIR).
  $PEARLS_DIR            Path to the todos directory (alternative to
                         --pearls-dir).
  --todo-dir <path>      Deprecated alias for --pearls-dir.
  $PI_TODO_PATH          Deprecated alias for PEARLS_DIR. Use PEARLS_DIR
                         instead.
  --session <id>         Session id used for claim/release (default:
                         $PEARLS_SESSION or cli:<user>@<host>).
  --json                 Emit stable JSON (identical to Pi's todo tool output),
                         suitable for any agent that parses tool results.
  --color / --no-color  Force colorized output on/off. Default: auto —
                         colors only when stdout is a terminal, so piped
                         output is plain. Also honors $NO_COLOR,
                         $FORCE_COLOR and $CLICOLOR_FORCE.
  --no-gc                Deprecated no-op: automatic archiving was
                         removed. Pearls retire only via 'pearls archive'.
  -h, --help             Show this help.
      --version          Print version and exit.

COMMANDS
  list                   List open + assigned todos (default human output).
                         Closed todos are hidden whether they are top-level
                         or children of an epic. --tag <t> (repeatable)
                         filters to todos carrying every given tag.
  list-all               List every todo including closed. Add --archived to
                         include todos 'pearls archive' has moved to
                         <todos-dir>/archive. --tag <t> (repeatable)
                         filters like on list.
  list-tags              Count tags on open + assigned todos, like
                         'sort | uniq -c'. Add --closed to include closed
                         todos; --archived folds in the archive too.
  tags                   Alias for list-tags.
  search [filters]       Filter todos. At least one of:
                           -f, --fuzzy <term>      Fuzzy-match id/title/
                                                    tags/status/assignee.
                           -p, --priority <0-4>    Exact priority match.
                           -c, --child-of <id>     Only todos whose parent
                                                    field equals <id>.
                         Prints one line per match: 'T<id>  <title>'.
                         Closed todos are excluded unless --closed is
                         passed. Use --json for the same shape as
                         list --json.
  get <id>               Print a single todo (id may be T<hex>, M<hex> or
                         the bare <hex>; TODO-<hex> is still accepted).
  show <id>              Alias for get.
  create <title...>      Create a new todo. Flags: --tag <t> (repeatable),
                         --status <s>, --body <text>, --body-file <file>,
                         --stdin-body, --priority <0-4>, --parent <id>,
                         --type <todo|memory> (default: todo),
                         --slug <text> (filename slug; defaults to the
                         title).
  update <id>            Update a todo. Flags: --title, --status, --tag
                         (repeatable, replaces), --body, --body-file,
                         --stdin-body, --priority <0-4>, --parent <id>
                         (pass empty string to clear), --slug <text>
                         (renames the file; --title alone does not).
  edit [-i | --interactive] <id>
                         Open the .md file in $EDITOR (default: vi) and wait.
                         With update flags instead, edit works like update.
  append <id>            Append markdown to a todo's body. Body sources as
                         for create.
  delete <id>            Delete a todo.
  close <id>             Shortcut for update --status closed.
  reopen <id>            Shortcut for update --status open.
  archive                Archive every pearl that has been closed for N
                         days (N = archiveDays from settings.json, which
                         gcDays is a legacy alias for; --days <n> overrides,
                         --days 0 archives all closed pearls). --dry-run
                         previews without moving anything. Nothing is ever
                         archived automatically — this command is the only
                         way pearls retire.
  claim <id>             Claim a todo for the current session. --force to
                         steal from another session.
  release <id>           Release the current session's assignment. --force
                         to release someone else's.
  memories               List memories (same format as list, but filtered
                         to type=Memory entries). --tag <t> (repeatable)
                         filters like on list.
  dir                    Print the resolved todos directory.
  path <id>              Print the absolute path to a todo's .md file.
  view <id> [vv-args]    Open the pearl in vv (the markdown and HTML
                         viewer), which renders it in your browser. pearls
                         runs vv in the foreground and exits with its
                         status; extra args after <id> are passed to vv
                         (a port, or flags after -- , e.g.
                         'pearls view <id> -- -n' for one-shot mode).
                         Requires vv on $PATH.
  vv <id> [vv-args]      Alias for view.
  mdv <id> [mdv-args]    Alias for view (mdv was vv's predecessor).
  reslug <id>            Re-derive the filename slug from the todo's current
                         title and rename the file.
  migrate-filenames      Bring filenames up to date: todos still using the
                         old <hex>.md scheme become T<hex>-<slug>.md, and
                         memories still lettered T become M<hex>-<slug>.md.
                         A legacy .pi/todos directory is moved to .pi/pearls.
                         --dry-run to preview, --force to disambiguate a
                         name that is already taken.
  migrate-layout        Bring every pearl up to the canonical YAML front
                         matter format: legacy JSON metadata (a bare block
                         at the top of the file, or a footer after a ---
                         separator) is rewritten between --- fences.
                         --dry-run previews. Legacy files are always
                         readable, so the command is never required; it
                         also drops the stale "layout" key from
                         settings.json.
  migrate-dir           Move the pearls directory from its legacy .pi/pearls
                         (or .pi/todos) location to pearls/ at the project
                         root — the location the walk-up search prefers.
                         Refuses when pearls/ already exists and is
                         non-empty. --dry-run previews. Nothing ever moves
                         automatically; this command is the only way.
  summarize-memories   List memory index (title + ID only, no bodies).
                         --closed to include closed/stale memories.
                         Use --json for machine-readable output.
  refine <id>           Print a refinement prompt for the todo. The agent
                         should ask the user clarifying questions before
                         rewriting the todo.
  quickstart             Print an agent-oriented guide to using pearls.
  version                Print the pearls version (same as --version).
  completions <shell>    Print shell completion scripts to stdout. Shells:
                         zsh. Install with:
                           pearls completions zsh > "\${fpath[1]}/_pearls"
  help                   Show this help.

OUTPUT
  Human mode is the default and matches the "Assigned / Open / Closed"
  sections used by the underlying todo tool. --json produces a stable
  JSON payload (the same one Pi's todo tool returns to an LLM), so any
  agent that can run a shell command can parse pearls output directly.

PAGER
  On a terminal, human output is piped through $PEARLS_PAGER, falling
  back to $PAGER, then "less". When less is used, pearls ensures LESS
  contains FRX (quit-if-one-screen, pass colors, no alternate screen),
  adding any missing flags to your existing configuration. Set
  PEARLS_PAGER="" to disable. Piped or --json output is never paged.

EXAMPLES
  pearls create "Write README" --tag docs --body "Explain storage format"
  pearls list --json
  pearls search -f readme              # open/assigned todos mentioning "readme"
  pearls search -f readme --closed     # include closed ones too
  pearls list-tags                     # count tags on open/assigned todos
  pearls list --tag docs               # only todos tagged docs
  pearls list --tag docs --tag readme  # todos carrying BOTH tags
  pearls search -p 0                   # only priority-0 todos
  pearls search -c Tdeadbeef           # children of Tdeadbeef
  pearls append Tdeadbeef --stdin-body < notes.md
  pearls view Tdeadbeef               # render it in your browser via vv
  pearls close Tdeadbeef
  pearls archive --days 0 --dry-run   # preview archiving all closed pearls
  pearls create "Long title here" --slug short-name
  pearls migrate-filenames --dry-run
  pearls migrate-layout                # rewrite legacy JSON pearls as YAML front matter
  pearls migrate-dir --dry-run         # preview moving .pi/pearls to pearls/
  PI_TODO_PATH=./todos pearls list
`;

const QUICKSTART = `pearls quickstart — an agent's guide to driving the todo list

WHAT THIS IS
  pearls is a CLI for a shared todo backlog living in
  pearls/T<id>-<slug>.md, alongside memories in M<id>-<slug>.md.
  Files are committed to the repo, so humans and agents on every checkout
  see the same list. Any agent that can run a shell command can use it.

THE TYPICAL LOOP
  1. Discover work:
       pearls list --json
     The JSON has three buckets: assigned (claimed by some session),
     open (unclaimed), and closed. Pick something from open, or pick
     up something already assigned to your own session.

  2. Claim it so other agents don't double up:
       pearls claim T<id> --session "$AGENT_ID"
     Use a stable session id per agent run; pearls also reads
     $PEARLS_SESSION. Add --force to steal a stale claim.

  3. Do the work. Record progress as you go:
       pearls append T<id> --stdin-body <<'EOF'
       Tried X, hit Y, switching to Z.
       EOF

  4. Finish:
       pearls close T<id>
     close clears the assignment automatically.

CREATING WORK
  pearls create "Short imperative title" \\
    --tag area --tag kind \\
    --stdin-body <<'EOF'
  Why this matters, what 'done' looks like, links to context.
  EOF

  Keep titles short and imperative. Put detail in the body — agents and
  humans both read it. Tags are free-form; reuse what's already in use
  (check 'pearls list --json' to see existing tags).

INSPECTING / SEARCHING
  pearls get T<id>                # full body
  pearls search -f <query>        # fuzzy match across id/title/tags/status
  pearls search -f <query> --closed  # include closed todos
  pearls list-tags                # see which tags are in use
  pearls list --tag docs          # only pearls tagged docs (repeatable: AND)
  pearls search -p 0              # priority 0 todos
  pearls search -c T<id>          # children of <id>
  pearls list-all                 # everything, including closed

IDS AND FILENAMES
  Ids are written as T<hex> for todos and M<hex> for memories — the same
  letter the file on disk carries. Every command also accepts the bare
  <hex>, the other letter, and the older TODO-<hex> form, so any id you
  have lying around still works.

  On disk a todo is T<hex>-<slug>.md and a memory is M<hex>-<slug>.md. The
  hex is the id and is what every command resolves; the letter follows the
  entry's type and the slug is derived from the title, both so the
  directory is readable. The slug does not change when you retitle (use
  'pearls reslug <id>' or 'pearls update <id> --slug <text>' for that).
  Files named <hex>.md predate this scheme, still work, and can be
  converted with 'pearls migrate-filenames'.

FILE LAYOUT
  Each pearl is a markdown file with Obsidian-compatible YAML front
  matter: the file opens with a --- fence, the metadata, a closing ---,
  then the markdown body (which starts with a # Title heading; the
  front matter title is the canonical one). Unset fields are omitted;
  datetimes are UTC YYYY-MM-DDTHH:mm:ssZ. Two legacy layouts — a bare
  JSON block at the top, or a JSON footer after a trailing --- line —
  are still read indefinitely, and any write rewrites the file as YAML
  front matter. 'pearls migrate-layout' bulk-converts a directory.

DIRECTORY
  The backlog lives in pearls/ at the project root; the walk-up search
  still finds legacy .pi/pearls and .pi/todos locations (and prefers
  pearls/ whenever both exist). 'pearls migrate-dir' moves a legacy
  directory to the canonical location; nothing ever moves automatically.

ARCHIVE
  'pearls archive' moves pearls closed longer than archiveDays (gcDays is
  a legacy alias) to pearls/archive (--days <n> overrides, --days 0
  archives all closed pearls, --dry-run previews). They drop out of
  list/list-all but 'pearls get <id>' and 'pearls list-all --archived'
  still reach them. 'pearls delete' is a real delete and is still for
  mistakes only. Nothing is archived automatically — the command is the
  only way pearls retire.

OUTPUT FOR AGENTS
  Add --json to list / search / get / create / update for a stable
  machine-readable payload. The shape matches Pi's /todos tool exactly,
  so any code that already parses Pi tool output works here unchanged.

WHAT NOT TO DO
  - Don't edit pearls/*.md by hand while pearls is running; the lock
    files (.lock) coordinate concurrent writers. Renaming a file by hand is
    survivable as long as the T<hex>- / M<hex>- prefix stays intact — that
    hex is the id — but 'pearls reslug' is the safe way to do it.
  - Don't reuse another session's id to bypass claim/release; use --force
    if you genuinely need to steal, so the audit trail is honest.
  - Don't delete todos to "close" them — use 'pearls close'. Deletes are
    for mistakes only.

SEE ALSO
  pearls help     full command reference and global flags
`;

// ---------------------------------------------------------------------------
// Command dispatch
// ---------------------------------------------------------------------------

interface RunContext {
	todosDir: string;
	ctx: ReturnType<typeof makeCtx>;
	json: boolean;
	color: boolean;
	flags: Record<string, string | boolean>;
	positional: string[];
}

async function main(argv: string[]): Promise<void> {
	let parsed: ParsedArgs;
	try {
		parsed = parseArgs(argv);
	} catch (err) {
		if (err instanceof CliError) fail(err.message, 2);
		throw err;
	}

	// Start the pager before the first byte of human output. JSON and
	// piped output skip it entirely; when the pager is running, its stdout
	// is the terminal, so color detection below treats output as a TTY.
	// --version is a single line — no need to page it (git does the same).
	// A foreground editor or viewer needs the terminal to itself.
	const editHasFields = parsed.command === "edit" &&
		["title", "status", "tag", "body", "body-file", "stdin-body", "priority", "parent", "slug"]
			.some(key => key in parsed.flags);
	initPager({
		disabled:
			Boolean(parsed.flags.json) ||
			Boolean(parsed.flags.version) ||
			parsed.command === "version" ||
			(parsed.command === "edit" && !editHasFields) ||
			parsed.command === "view" ||
			parsed.command === "vv" ||
			parsed.command === "mdv",
	});

	if (parsed.flags.version || parsed.command === "version") {
		out(VERSION + "\n");
		await endOutput();
		return;
	}
	if (parsed.flags.help || parsed.command === "help") {
		out(HELP);
		await endOutput();
		return;
	}
	// Bare `pearls` lists, like `git status`-style zero-arg commands; --help
	// and `help` above are the explicit ways to see the reference.
	parsed.command ??= "list";

	if (parsed.flags.interactive && (parsed.command !== "edit" || editHasFields)) {
		throw new CliError("--interactive is for edit only and cannot be combined with update flags");
	}

	// Resolve todos dir. --pearls-dir sets PEARLS_DIR (highest priority).
	// --todo-dir and PI_TODO_PATH are deprecated aliases; warn when used.
	if (typeof parsed.flags["pearls-dir"] === "string") {
		process.env.PEARLS_DIR = parsed.flags["pearls-dir"];
	} else if (typeof parsed.flags["todo-dir"] === "string") {
		process.stderr.write(
			"pearls: warning: --todo-dir is deprecated. " +
			"Use --pearls-dir instead.\n",
		);
		process.env.PEARLS_DIR = parsed.flags["todo-dir"];
	} else if (hasPiTodoPathDeprecation()) {
		process.stderr.write(
			"pearls: warning: PI_TODO_PATH is deprecated. " +
			"Use PEARLS_DIR instead.\n",
		);
	}
	const cwd = process.cwd();
	const todosDir = getTodosDir(cwd);

	const sessionId =
		typeof parsed.flags.session === "string" ? parsed.flags.session : defaultSessionId();
	const ctx = makeCtx({ cwd, sessionId });

	// Mirror the extension's session_start: ensure the dir exists. Pearls
	// are never archived or deleted automatically.
	await ensureTodosDir(todosDir);

	const run: RunContext = {
		todosDir,
		ctx,
		json: Boolean(parsed.flags.json),
		// When the pager is running, the bytes we emit land on the terminal
		// via the pager's own stdout, so color as if we were the TTY.
		color: colorEnabled(
			parsed.flags["no-color"]
				? "never"
				: parsed.flags.color
					? "always"
					: "auto",
			pagerActive() ? { isTTY: true } : process.stdout,
		),
		flags: parsed.flags,
		positional: parsed.positional,
	};

	switch (parsed.command) {
		case "list":
			return await cmdList(run, { includeClosed: false });
		case "list-all":
			return await cmdList(run, { includeClosed: true });
		case "list-tags":
		case "tags":
			return await cmdListTags(run);
		case "memories":
			return await cmdMemories(run);
		case "search":
			return await cmdSearch(run);
		case "get":
		case "show":
			return await cmdGet(run);
		case "create":
		case "new":
		case "add":
			return await cmdCreate(run);
		case "edit":
			return editHasFields ? await cmdUpdate(run) : await cmdEditInteractive(run);
		case "update":
			return await cmdUpdate(run);
		case "append":
			return await cmdAppend(run);
		case "delete":
		case "rm":
			return await cmdDelete(run);
		case "close":
			return await cmdSetStatus(run, "closed");
		case "reopen":
		case "open":
			return await cmdSetStatus(run, "open");
		case "claim":
			return await cmdClaim(run);
		case "release":
			return await cmdRelease(run);
		case "archive":
			return await cmdArchive(run);
		case "dir":
			out(todosDir + "\n");
			return;
		case "path":
			return cmdPath(run);
		case "view":
		case "vv":
		case "mdv":
			return await cmdView(run);
		case "reslug":
			return await cmdReslug(run);
		case "migrate-filenames":
			return await cmdMigrateFilenames(run);
	case "migrate-layout":
			return await cmdMigrateLayout(run);
	case "migrate-dir":
			return await cmdMigrateDir(run);
	case "summarize-memories":
			return await cmdSummarizeMemories(run);
		case "refine":
			return await cmdRefine(run);
	case "quickstart":
			out(QUICKSTART);
			return;
	case "completions":
			return cmdCompletions(run);
		default:
			fail(`Unknown command: ${parsed.command}. Try 'pearls help'.`, 2);
	}
}

// ---- list / list-all ------------------------------------------------------

async function cmdList(
	run: RunContext,
	opts: { includeClosed: boolean },
): Promise<void> {
	const allTodos = await listTodos(run.todosDir);
	// --archived merges retired pearls into the same sorted listing.
	if (run.flags.archived) {
		allTodos.push(...(await listTodos(getTodoArchiveDir(run.todosDir))));
		allTodos.sort(compareTodosForList);
	}
	const todos = filterByTags(
		allTodos.filter((t) => t.type !== "memory"),
		getTags(run.flags),
	);
	const listed = opts.includeClosed
		? todos
		: (() => {
				const { assignedTodos, openTodos } = splitTodosByAssignment(todos);
				return [...assignedTodos, ...openTodos];
			})();

	if (run.json) {
		printJsonList(listed);
	} else {
		// Pass the filter through: `list` hides closed pearls, so it must hide
		// closed children of an epic too, or the tree contradicts the sections.
		printHumanList(run, listed, todos, { includeClosed: opts.includeClosed });
	}
}

// ---- list-tags -------------------------------------------------------------

interface TagCount {
	tag: string;
	count: number;
}

function countTags(todos: TodoFrontMatter[]): TagCount[] {
	const counts = new Map<string, number>();
	for (const todo of todos) {
		for (const tag of todo.tags ?? []) {
			const normalized = tag.trim();
			if (!normalized) continue;
			counts.set(normalized, (counts.get(normalized) ?? 0) + 1);
		}
	}
	return [...counts.entries()]
		.map(([tag, count]) => ({ tag, count }))
		.sort((a, b) => a.tag.localeCompare(b.tag));
}

async function cmdListTags(run: RunContext): Promise<void> {
	const allTodos = await listTodos(run.todosDir);
	if (run.flags.archived) {
		allTodos.push(...(await listTodos(getTodoArchiveDir(run.todosDir))));
	}
	const todos = allTodos.filter((t) => t.type !== "memory");
	const candidates = run.flags.closed
		? todos
		: (() => {
				const { assignedTodos, openTodos } = splitTodosByAssignment(todos);
				return [...assignedTodos, ...openTodos];
			})();
	const tags = countTags(candidates);

	if (run.json) {
		process.stdout.write(JSON.stringify(tags, null, 2) + "\n");
		return;
	}

	if (tags.length === 0) {
		out("No tags.\n");
		return;
	}
	for (const entry of tags) {
		out(`${String(entry.count).padStart(4, " ")} ${entry.tag}\n`);
	}
}

// ---- memories --------------------------------------------------------------

async function cmdMemories(run: RunContext): Promise<void> {
	const allTodos = await listTodos(run.todosDir);
	const memories = filterByTags(
		allTodos.filter((t) => t.type === "memory"),
		getTags(run.flags),
	);

	if (run.json) {
		printJsonList(memories);
	} else {
		printHumanList(run, memories, memories);
	}
}

// ---- search ---------------------------------------------------------------

async function cmdSearch(run: RunContext): Promise<void> {
	const fuzzy =
		typeof run.flags.fuzzy === "string" && run.flags.fuzzy.trim()
			? run.flags.fuzzy.trim()
			: undefined;
	const priority = getPriority(run.flags);
	const childOf = (() => {
		const v = run.flags["child-of"];
		if (v === undefined) return undefined;
		if (typeof v !== "string" || !v.trim()) {
			throw new CliError("--child-of requires a T<hex> id");
		}
		const validated = validateTodoId(v);
		if ("error" in validated) {
			throw new CliError(`--child-of: ${validated.error}`);
		}
		return validated.id;
	})();

	if (fuzzy === undefined && priority === undefined && childOf === undefined) {
		throw new CliError(
			"search requires at least one of -f/--fuzzy, -p/--priority, -c/--child-of",
		);
	}
	if (run.positional.length > 0) {
		throw new CliError(
			"search no longer accepts positional terms; use -f/--fuzzy <term>",
		);
	}

	const includeClosed = Boolean(run.flags.closed);

	const all = await listTodos(run.todosDir);
	let candidates = includeClosed
		? all
		: (() => {
				const { assignedTodos, openTodos } = splitTodosByAssignment(all);
				return [...assignedTodos, ...openTodos];
			})();

	if (priority !== undefined) {
		candidates = candidates.filter((t) => t.priority === priority);
	}
	if (childOf !== undefined) {
		candidates = candidates.filter((t) => t.parent === childOf);
	}

	const matches = fuzzy ? filterTodos(candidates, fuzzy) : candidates;

	if (run.json) {
		// Same three-section shape as list --json so agents can parse it
		// with the same code path. Closed bucket will be empty unless
		// --closed was passed.
		printJsonList(matches);
		return;
	}

	if (matches.length === 0) {
		// Exit 0 with no output keeps shell pipelines clean; a caller can
		// detect "no hits" by checking `wc -l`.
		return;
	}

	for (const todo of matches) {
		const id = formatTodoId(todo.id, todo.type);
		const pri = todo.priority !== undefined ? `[P${todo.priority}] ` : "[P?] ";
		const title = todo.title || "(untitled)";
		if (run.color) {
			const closed = isClosedStatus(todo.status);
			out(
				`${colorPearlId(id, closed)}  ${colorPriorityTag(todo.priority, closed)} ${
					closed ? dim(title) : title
				}\n`,
			);
		} else {
			out(`${id}  ${pri}${title}\n`);
		}
	}
}

// ---- get ------------------------------------------------------------------

function resolveId(run: RunContext): string {
	const raw =
		(typeof run.flags.id === "string" && run.flags.id) ||
		run.positional[0];
	if (!raw) throw new CliError("todo id required");
	const validated = validateTodoId(raw);
	if ("error" in validated) throw new CliError(validated.error);
	return validated.id;
}

async function cmdGet(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = getTodoPath(run.todosDir, id);
	const todo = await ensureTodoExists(filePath, id);
	if (!todo) fail(`Todo ${formatTodoId(id)} not found`, 1);
	if (run.json) printJsonTodo(todo);
	else printHumanTodo(run, todo);
}

// ---- create ---------------------------------------------------------------

async function cmdCreate(run: RunContext): Promise<void> {
	// Title from --title or from positional (joined), to keep quoting loose.
	let title = typeof run.flags.title === "string" ? run.flags.title : undefined;
	if (!title && run.positional.length > 0) {
		title = run.positional.join(" ");
	}
	if (!title || !title.trim()) throw new CliError("title required (positional or --title)");

	const tags = getTags(run.flags) ?? [];
	const status =
		typeof run.flags.status === "string" && run.flags.status.trim()
			? run.flags.status.trim()
			: "open";
	const priority = getPriority(run.flags);
	const parent = getParent(run.flags);
	const providedBody = (await readBody(run.flags)) ?? "";
	// Seed every new pearl with a `# <title>` heading and a `## Description`
	// section so bodies have a predictable shape. Provided body content
	// lands under Description.
	const descriptionContent = providedBody.replace(/^\s+|\s+$/g, "");
	const body =
		`# ${title}\n\n## Description\n\n` +
		(descriptionContent ? descriptionContent + "\n" : "");

	// Filename slug: --slug if given, else derived from the title. It is
	// frozen from here on; see `reslug` / `update --slug` to change it.
	const slug = slugifyTodo(
		typeof run.flags.slug === "string" && run.flags.slug.trim()
			? run.flags.slug
			: title,
	);
	const id = await generateTodoId(run.todosDir);
	const todoType = typeof run.flags.type === "string" && run.flags.type.toLowerCase() === "memory" ? "memory" as const : undefined;
	// Memories are prefixed M, todos T, so a directory listing separates them.
	const filePath = newTodoPath(run.todosDir, id, slug, todoType);
	const todo: TodoRecord = {
		id,
		title,
		tags,
		status,
		created_at: new Date().toISOString(),
		priority,
		parent: parent ?? undefined,
		type: todoType,
		slug,
		body,
	};

	const result = await withTodoLock(run.todosDir, id, run.ctx, async () => {
		await writeTodoFile(filePath, todo);
		return todo;
	});
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

// ---- interactive edit -----------------------------------------------------

async function cmdEditInteractive(run: RunContext): Promise<void> {
	const id = resolveId(run);
	if (run.json) throw new CliError("interactive edit does not produce JSON; use update flags with --json");
	const result = await withTodoLock(run.todosDir, id, run.ctx, async () => {
		const filePath = path.resolve(getTodoPath(run.todosDir, id));
		if (!existsSync(filePath)) throw new Error(`pearl ${formatTodoId(id)} not found`);
		const editor = process.env.EDITOR?.trim() || "vi";
		// EDITOR can be a command such as 'code --wait'. Only the user's
		// editor setting is shell syntax; the pearl path is always one argument.
		return existsSync(editor)
			? await runForeground(editor, [filePath])
			: await runForeground("sh", ["-c", `exec ${editor} "$1"`, "pearls-edit", filePath]);
	});
	if (typeof result !== "number") fail(result.error);
	// Propagate failure only after withTodoLock has released the lock.
	process.exitCode = result;
}

// ---- update ---------------------------------------------------------------

async function cmdUpdate(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = getTodoPath(run.todosDir, id);
	if (!existsSync(filePath)) fail(`Todo ${formatTodoId(id)} not found`);

	const title = typeof run.flags.title === "string" ? run.flags.title : undefined;
	const status = typeof run.flags.status === "string" ? run.flags.status : undefined;
	const tags = getTags(run.flags);
	const body = await readBody(run.flags);
	const priority = getPriority(run.flags);
	const parent = getParent(run.flags);
	// Only an explicit --slug renames the file. Retitling deliberately does
	// not: it would churn git history and invalidate paths people have
	// copied. Use `pearls reslug <id>` to re-derive from the title.
	const slug =
		typeof run.flags.slug === "string" && run.flags.slug.trim()
			? slugifyTodo(run.flags.slug)
			: undefined;

	if (
		title === undefined &&
		status === undefined &&
		tags === undefined &&
		body === undefined &&
		priority === undefined &&
		parent === undefined &&
		slug === undefined
	) {
		throw new CliError(
			"update requires at least one of --title, --status, --tag, --body, --body-file, --stdin-body, --priority, --parent, --slug",
		);
	}

	const result = await withTodoLock(run.todosDir, id, run.ctx, async () => {
		const existing = await ensureTodoExists(filePath, id);
		if (!existing) return { error: `Todo ${formatTodoId(id)} not found` } as const;
		existing.id = id;
		if (title !== undefined) existing.title = title;
		if (status !== undefined) existing.status = status;
		if (tags !== undefined) existing.tags = tags;
		if (body !== undefined) existing.body = body;
		if (priority !== undefined) existing.priority = priority;
		if (parent !== undefined) existing.parent = parent ?? undefined;
		if (slug !== undefined) existing.slug = slug;
		if (!existing.created_at) existing.created_at = new Date().toISOString();
		clearAssignmentIfClosed(existing);
		await writeTodoFile(filePath, existing);
		if (slug !== undefined) {
			await renameTodoFile(run.todosDir, existing, filePath);
		}
		return existing;
	});
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

// ---- append ---------------------------------------------------------------

async function cmdAppend(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = getTodoPath(run.todosDir, id);
	if (!existsSync(filePath)) fail(`Todo ${formatTodoId(id)} not found`);

	const body = await readBody(run.flags);
	if (!body || !body.trim()) throw new CliError("append requires --body, --body-file, or --stdin-body");

	const result = await withTodoLock(run.todosDir, id, run.ctx, async () => {
		const existing = await ensureTodoExists(filePath, id);
		if (!existing) return { error: `Todo ${formatTodoId(id)} not found` } as const;
		return await appendTodoBody(filePath, existing, body);
	});
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

// ---- reslug ---------------------------------------------------------------

async function cmdReslug(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = getTodoPath(run.todosDir, id);
	if (!existsSync(filePath)) fail(`Todo ${formatTodoId(id)} not found`);

	const result = await withTodoLock(run.todosDir, id, run.ctx, async () => {
		const existing = await ensureTodoExists(filePath, id);
		if (!existing) return { error: `Todo ${formatTodoId(id)} not found` } as const;
		existing.slug = slugifyTodo(existing.title);
		await writeTodoFile(filePath, existing);
		const newPath = await renameTodoFile(run.todosDir, existing, filePath);
		return { todo: existing, path: newPath } as const;
	});
	if (typeof result === "object" && "error" in result) {
		fail((result as { error: string }).error);
	}

	const { todo, path: newPath } = result as { todo: TodoRecord; path: string };
	if (run.json) {
		process.stdout.write(
			JSON.stringify({
				id: formatTodoId(todo.id, todo.type),
				slug: todo.slug,
				path: path.resolve(newPath),
			}) + "\n",
		);
	} else if (!run.flags.quiet) {
		out(path.resolve(newPath) + "\n");
	}
}

// ---- migrate-filenames ----------------------------------------------------

async function cmdMigrateFilenames(run: RunContext): Promise<void> {
	const result = await migrateTodoFilenames({
		todosDir: run.todosDir,
		ctx: run.ctx,
		dryRun: Boolean(run.flags["dry-run"]),
		force: Boolean(run.flags.force),
	});

	if (run.json) {
		process.stdout.write(JSON.stringify(result, null, 2) + "\n");
	} else {
		const verb = run.flags["dry-run"] ? "would rename" : "renamed";
		if (result.dirMove) {
			const moveVerb = result.dirMove.method === "dry-run" ? "would move" : "moved";
			out(`${moveVerb} directory ${result.dirMove.from} -> ${result.dirMove.to}\n`);
		}
		for (const rename of result.renamed) {
			const where = rename.archived ? " (archive)" : "";
			out(`${rename.from} -> ${rename.to}${where}\n`);
		}
		out(
			`${verb} ${result.renamed.length} file(s), ${result.unchanged} already current\n`,
		);
	}

	for (const err of result.errors) {
		process.stderr.write(`pearls: ${err}\n`);
	}
	if (result.errors.length > 0) process.exitCode = 1;
}

// ---- migrate-layout -----------------------------------------------------

async function cmdMigrateLayout(run: RunContext): Promise<void> {
	const result = await migrateTodoLayout({
		todosDir: run.todosDir,
		ctx: run.ctx,
		dryRun: Boolean(run.flags["dry-run"]),
	});

	if (run.json) {
		process.stdout.write(JSON.stringify(result, null, 2) + "\n");
	} else {
		const verb = run.flags["dry-run"] ? "would rewrite" : "rewrote";
		for (const entry of result.migrated) {
			const where = entry.archived ? " (archive)" : "";
			out(`${entry.file}${where}\n`);
		}
		out(
			`${verb} ${result.migrated.length} file(s) to YAML front matter, ` +
			`${result.unchanged} already in YAML front matter\n`,
		);
		if (result.settingsUpdated) {
			if (run.flags["dry-run"]) {
				out("would remove the stale \"layout\" key from settings.json\n");
			} else {
				out("removed the stale \"layout\" key from settings.json\n");
			}
		}
	}

	for (const err of result.errors) {
		process.stderr.write(`pearls: ${err}\n`);
	}
	if (result.errors.length > 0) process.exitCode = 1;
}

// ---- migrate-dir ----------------------------------------------------------

async function cmdMigrateDir(run: RunContext): Promise<void> {
	const result = await migrateTodoDir({
		todosDir: run.todosDir,
		dryRun: Boolean(run.flags["dry-run"]),
	});

	if (run.json) {
		process.stdout.write(JSON.stringify(result, null, 2) + "\n");
	} else {
		if (result.move) {
			const verb = result.move.method === "dry-run" ? "would move" : "moved";
			out(`${verb} directory ${result.move.from} -> ${result.move.to}\n`);
		} else if (result.noopReason) {
			out(`nothing to do: ${result.noopReason}\n`);
		}
	}

	for (const err of result.errors) {
		process.stderr.write(`pearls: ${err}\n`);
	}
	if (result.errors.length > 0) process.exitCode = 1;
}

// ---- delete ---------------------------------------------------------------

async function cmdDelete(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const result = await deleteTodo(run.todosDir, id, run.ctx);
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else if (!run.flags.quiet) {
		out(`Deleted ${formatTodoId(id, (result as TodoRecord).type)}\n`);
	}
}

// ---- status shortcuts -----------------------------------------------------

async function cmdSetStatus(run: RunContext, status: string): Promise<void> {
	const id = resolveId(run);
	const result = await updateTodoStatus(run.todosDir, id, status, run.ctx);
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

// ---- claim / release ------------------------------------------------------

async function cmdClaim(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const result = await claimTodoAssignment(
		run.todosDir,
		id,
		run.ctx,
		Boolean(run.flags.force),
	);
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

async function cmdRelease(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const result = await releaseTodoAssignment(
		run.todosDir,
		id,
		run.ctx,
		Boolean(run.flags.force),
	);
	if (typeof result === "object" && "error" in result) fail(result.error);

	if (run.json) printJsonTodo(result as TodoRecord);
	else printHumanTodo(run, result as TodoRecord);
}

// ---- archive ----------------------------------------------------------------

async function cmdArchive(run: RunContext): Promise<void> {
	// Bulk by design: archive takes no pearl id. It retires every pearl
	// that has been closed for N days — and it is the only thing that
	// ever does; automatic GC is gone.
	if (run.positional.length > 0) {
		throw new CliError(
			"archive takes no pearl id; it archives every pearl closed N days ago",
		);
	}
	let days: number;
	if (run.flags.days !== undefined) {
		const n = Number(run.flags.days);
		if (!Number.isInteger(n) || n < 0) {
			throw new CliError("--days requires a whole number of days (0 or more)");
		}
		days = n;
	} else {
		const settings = await readTodoSettings(run.todosDir);
		days = settings.archiveDays;
	}
	const dryRun = Boolean(run.flags["dry-run"]);
	const result: ArchiveClosedTodosResult = await archiveClosedTodos(
		run.todosDir,
		days,
		dryRun,
	);

	if (run.json) {
		process.stdout.write(JSON.stringify(result, null, 2) + "\n");
		return;
	}
	const verb = dryRun ? "Would archive" : "Archived";
	for (const a of result.archived) {
		if (run.color) {
			out(`${colorPearlId(a.displayId, true)}  ${dim(a.title)}\n`);
		} else {
			out(`${a.displayId}  ${a.title}\n`);
		}
	}
	out(
		`${dryRun ? "would archive" : "archived"} ${result.archived.length} pearl(s) closed more than ${days} day(s) ago\n`,
	);
}

// ---- path -----------------------------------------------------------------

function cmdPath(run: RunContext): void {
	const id = resolveId(run);
	out(path.resolve(getTodoPath(run.todosDir, id)) + "\n");
}

// ---- view ------------------------------------------------------------------

async function cmdView(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = path.resolve(getTodoPath(run.todosDir, id));
	if (!existsSync(filePath)) {
		fail(`pearl ${formatTodoId(id)} not found`, 1);
	}
	// Anything after <id> passes straight through to vv — e.g. a port
	// number positionally, or vv flags behind a `--` separator
	// (`pearls view <id> -- -n` for one-shot mode).
	const passthrough =
		typeof run.flags.id === "string" ? run.positional : run.positional.slice(1);

	// Node offers no exec(3), so this is the next best thing: vv inherits
	// our stdio, signals (including Ctrl+Z suspend) are forwarded to it,
	// and pearls exits when — and how — vv does. If pearls dies before vv
	// finishes, vv is orphaned but keeps running (it shuts itself down
	// when its pages close).
	await endOutput();
	process.exitCode = await runForeground("vv", [filePath, ...passthrough]).catch((err: NodeJS.ErrnoException) =>
		fail(`vv: ${err.message}`, err.code === "ENOENT" ? 127 : 1),
	);
}

const FORWARDED_SIGNALS = ["SIGINT", "SIGTERM", "SIGHUP"] as const;

async function runForeground(command: string, args: string[]) {
	const child = spawn(command, args, { stdio: "inherit" });
	const forwardSignal = (signal: NodeJS.Signals) => child.kill(signal);
	for (const signal of FORWARDED_SIGNALS) {
		process.on(signal, forwardSignal);
	}
	// Ctrl+Z: the terminal stops the whole foreground process group, but a
	// process with a SIGTSTP handler installed is not stopped by default,
	// so that is the one signal to handle explicitly. Pass it on to the
	// child, drop our handler, and re-raise it so the kernel stops pearls
	// as well; the shell then regains control and `fg` resumes both.
	const suspend = () => {
		child.kill("SIGTSTP");
		process.removeListener("SIGTSTP", suspend);
		process.once("SIGCONT", onContinue);
		process.kill(process.pid, "SIGTSTP");
	};
	const onContinue = () => {
		child.kill("SIGCONT");
		process.on("SIGTSTP", suspend);
	};
	process.on("SIGTSTP", suspend);
	try {
		return await new Promise<number>((resolve, reject) => {
			child.once("error", reject);
			child.once("exit", (code, signal) => resolve(signal ? 128 + os.constants.signals[signal] : code ?? 1));
		});
	} finally {
		for (const signal of FORWARDED_SIGNALS) {
			process.removeListener(signal, forwardSignal);
		}
		process.removeListener("SIGTSTP", suspend);
		process.removeListener("SIGCONT", onContinue);
	}
}

// ---- summarize-memories ---------------------------------------------------

async function cmdSummarizeMemories(run: RunContext): Promise<void> {
	const allTodos = await listTodos(run.todosDir);
	const includeClosed = Boolean(run.flags.closed);
	let memories = allTodos.filter((t) => t.type === "memory");
	if (!includeClosed) {
		memories = memories.filter((t) => t.status !== "closed" && t.status !== "done");
	}

	if (run.json) {
		const entries = memories.map((m) => ({ id: formatTodoId(m.id, m.type), title: m.title }));
		process.stdout.write(JSON.stringify(entries, null, 2) + "\n");
	} else {
		if (memories.length === 0) {
			return;
		}
		for (const m of memories) {
			const id = formatTodoId(m.id, m.type);
			const title = m.title || "(untitled)";
			if (run.color) {
				const closed = isClosedStatus(m.status);
			out(
				`${colorPearlId(id, closed)} ${closed ? dim(title) : title}\n`,
			);
		} else {
			out(`${id} ${title}\n`);
		}
		}
	}
}

// ---- refine ---------------------------------------------------------------

async function cmdRefine(run: RunContext): Promise<void> {
	const id = resolveId(run);
	const filePath = getTodoPath(run.todosDir, id);
	const todo = await ensureTodoExists(filePath, id);
	if (!todo) fail(`Todo ${formatTodoId(id)} not found`, 1);

	const title = todo.title || "(untitled)";
	const prompt =
		`Let's refine task ${formatTodoId(id, todo.type)} "${title}": ` +
		"Ask me for the missing details needed to refine the todo together. " +
		"Do not rewrite the todo yet and do not make assumptions. " +
		"Ask clear, concrete questions and wait for my answers before drafting any structured description.";

	if (run.json) {
		process.stdout.write(
			JSON.stringify({ id: formatTodoId(id, todo.type), title, refine_prompt: prompt }) + "\n",
		);
	} else {
		out(prompt + "\n");
	}
}

// ---- completions ----------------------------------------------------------

function cmdCompletions(run: RunContext): void {
	const shell = run.positional[0] ?? "zsh";
	if (shell !== "zsh") {
		throw new CliError(`no completions available for '${shell}' (supported: zsh)`);
	}
	out(ZSH_COMPLETION);
}

// ---------------------------------------------------------------------------

main(process.argv.slice(2))
	.then(() => endOutput())
	.catch(async (err) => {
		// Flush the pager before exiting so error paths don't lose output.
		await endOutput();
		if (err instanceof CliError) fail(err.message, 2);
		process.stderr.write(
			`pearls: ${err instanceof Error ? err.message : String(err)}\n`,
		);
		if (process.env.PEARLS_DEBUG) {
			process.stderr.write(String((err as Error).stack ?? err) + "\n");
		}
		process.exit(1);
	});
