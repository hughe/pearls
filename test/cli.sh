#!/usr/bin/env bash
# pearls CLI smoke/integration tests.
#
# Exercises every command the CLI exposes against a scratch todos
# directory, asserting both human and --json output plus the on-disk
# file format. Designed to match the same checks used when developing
# the CLI: create -> list -> get -> update -> append -> claim/release
# -> close/reopen -> delete, plus error paths.
#
# Usage:
#   test/cli.sh                 # use tsx to run src/cli.ts (fast, no build)
#   PEARLS_BIN=dist test/cli.sh # build, then run dist/src/cli.js instead
#
# Exits non-zero on the first failing assertion.

set -euo pipefail

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

case "${PEARLS_BIN:-tsx}" in
	tsx)
		if [[ ! -x node_modules/.bin/tsx ]]; then
			echo "tsx not installed; run 'npm install' first." >&2
			exit 2
		fi
		PEARLS_CMD=(node_modules/.bin/tsx src/cli.ts)
		;;
	dist)
		# Always rebuild. Testing whether dist/ merely exists means a stale
		# build silently passes for the code it was built from, not the code
		# in the working tree.
		echo "Building pearls..." >&2
		npm run --silent build
		PEARLS_CMD=(node dist/src/cli.js)
		;;
	*)
		# Custom path to a cli entry point.
		PEARLS_CMD=(node "$PEARLS_BIN")
		;;
esac

WORK="$(mktemp -d -t pearls-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

export PEARLS_DIR="$WORK/todos"
# Deterministic session id so claim/release assertions are stable.
export PEARLS_SESSION="test-session"

# Absolute copy of PEARLS_CMD for runs from another directory (paths inside
# it are relative to $ROOT). Used by the legacy-directory-location tests,
# which must cd into a scratch project without the PEARLS_DIR override.
ABS_PEARLS_CMD=()
for _part in "${PEARLS_CMD[@]}"; do
	if [[ "$_part" == /* ]]; then
		ABS_PEARLS_CMD+=("$_part")
	elif [[ "$_part" == */* && -e "$ROOT/$_part" ]]; then
		ABS_PEARLS_CMD+=("$ROOT/$_part")
	else
		# Bare program names (node) and custom paths outside $ROOT stay as-is.
		ABS_PEARLS_CMD+=("$_part")
	fi
done
unset _part

pearls() {
	"${PEARLS_CMD[@]}" "$@"
}

# ---------------------------------------------------------------------------
# Assertion helpers
# ---------------------------------------------------------------------------

PASS=0
FAIL=0

pass() {
	PASS=$((PASS + 1))
	printf '  \033[32mok\033[0m %s\n' "$1"
}

fail() {
	FAIL=$((FAIL + 1))
	printf '  \033[31mFAIL\033[0m %s\n' "$1" >&2
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2" >&2
	fi
}

assert_contains() {
	local haystack="$1" needle="$2" desc="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$desc"
	else
		fail "$desc" "expected to contain: $needle"
		printf '       got: %s\n' "$haystack" >&2
	fi
}

assert_not_contains() {
	local haystack="$1" needle="$2" desc="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		pass "$desc"
	else
		fail "$desc" "expected NOT to contain: $needle"
	fi
}

assert_eq() {
	local got="$1" want="$2" desc="$3"
	if [[ "$got" == "$want" ]]; then
		pass "$desc"
	else
		fail "$desc" "want: $want"
		printf '       got: %s\n' "$got" >&2
	fi
}

assert_status() {
	# Runs "$@" and expects a specific exit code (first arg).
	local want="$1"; shift
	local desc="$1"; shift
	local got=0
	"$@" >/dev/null 2>&1 || got=$?
	if [[ "$got" == "$want" ]]; then
		pass "$desc"
	else
		fail "$desc" "exit want=$want got=$got while running: $*"
	fi
}

section() {
	printf '\n\033[1m%s\033[0m\n' "$1"
}

extract_id() {
	# Parse the first human-output line, which looks like:
	#   T<hex> <title>...   (M<hex> for memories)
	# Returns just the hex id, with no prefix letter.
	awk 'NR==1 { sub(/^[TM]/, "", $1); print $1; exit }'
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

section "help"
out="$(pearls help)"
assert_contains "$out" "pearls — agent-friendly todos" "help prints banner"
assert_contains "$out" "create <title...>" "help lists create command"
assert_contains "$out" "list-tags" "help lists list-tags command"
assert_contains "$out" "--json" "help documents --json"
assert_contains "$out" "quickstart" "help lists quickstart command"

section "quickstart"
out="$(pearls quickstart)"
assert_contains "$out" "agent's guide" "quickstart prints banner"
assert_contains "$out" "pearls claim" "quickstart shows the claim step"
assert_contains "$out" "--json" "quickstart mentions --json output"

section "dir command before any todos"
out="$(pearls dir)"
assert_eq "$out" "$WORK/todos" "dir resolves to \$PEARLS_DIR"

# A pearls invocation will ensure the dir exists.
[[ -d "$WORK/todos" ]] && pass "todos dir auto-created" || fail "todos dir auto-created"

section "create (human)"
out="$(pearls create "Write docs" --tag docs --tag readme --body "Initial body.")"
assert_contains "$out" "Write docs" "create prints title"
assert_contains "$out" "[docs, readme]" "create prints tags"
assert_contains "$out" "status: open" "create defaults to open"
assert_contains "$out" "Initial body." "create echoes body"
ID="$(printf '%s' "$out" | extract_id)"
if [[ ${#ID} -eq 8 ]]; then
	pass "id is 8-char hex ($ID)"
else
	fail "id is 8-char hex" "got '$ID'"
fi
assert_contains "$out" "T$ID" "create prints the id as T<hex>"
assert_not_contains "$out" "TODO-" "create does not print the old TODO- prefix"

# Ask the CLI where the file is rather than composing the path, so these
# assertions survive the next change to the filename scheme.
FILE="$(pearls path "$ID")"
[[ -f "$FILE" ]] && pass "todo file written at $FILE" || fail "todo file exists"
assert_eq "$(basename "$FILE")" "T$ID-write-docs.md" "filename is T<hex>-<slug>.md"

section "on-disk file format"
assert_eq "$(head -c3 "$FILE")" "---" "file opens with the --- YAML front matter fence"
assert_eq "$(head -1 "$FILE")" "---" "first line is exactly ---"
assert_contains "$(cat "$FILE")" "id: $ID" "front matter contains id"
assert_contains "$(cat "$FILE")" "title: Write docs" "front matter contains title"
assert_contains "$(cat "$FILE")" "tags: [docs, readme]" "front matter contains flow-style tags"
assert_contains "$(cat "$FILE")" "created_at: " "front matter contains created_at"
assert_contains "$(cat "$FILE")" "status: open" "front matter contains status"
assert_contains "$(cat "$FILE")" "Initial body." "body section present"
assert_contains "$(cat "$FILE")" "# Write docs" "body starts with title heading"
assert_contains "$(cat "$FILE")" "## Description" "body has Description subheading"
# Unset fields are omitted entirely: this pearl has no priority/parent/type.
assert_not_contains "$(sed -n '/^---$/,/^---$/p' "$FILE")" "priority" "unset fields are omitted (priority)"
assert_not_contains "$(sed -n '/^---$/,/^---$/p' "$FILE")" "parent" "unset fields are omitted (parent)"
# Datetimes are UTC Obsidian style: YYYY-MM-DDTHH:mm:ssZ, no milliseconds.
grep -qE 'created_at: [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$FILE" \
	&& pass "created_at is Obsidian-style UTC (YYYY-MM-DDTHH:mm:ssZ)" \
	|| fail "created_at is Obsidian-style UTC (YYYY-MM-DDTHH:mm:ssZ)"

section "create (--json shape)"
out="$(pearls create "Second task" --tag qa --json)"
# Agent JSON carries the same display form as human output.
assert_contains "$out" '"id": "T' "json get-shape uses the T prefix"
assert_contains "$out" '"title": "Second task"' "json contains title"
assert_contains "$out" '"tags": [' "json contains tags array"
assert_contains "$out" '"status": "open"' "json contains status"
ID2_PREFIX="$(printf '%s' "$out" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
[[ ${#ID2_PREFIX} -eq 8 ]] && pass "second id parsed ($ID2_PREFIX)" || fail "second id parsed"

section "list (human)"
out="$(pearls list)"
assert_contains "$out" "Assigned todos (0)" "list shows assigned section"
assert_contains "$out" "Open todos (2)" "list shows 2 open todos"
assert_contains "$out" "Closed todos (0)" "list shows 0 closed"
assert_contains "$out" "Write docs" "list includes first todo"
assert_contains "$out" "Second task" "list includes second todo"

# Bare `pearls` (no command) is shorthand for `pearls list`.
out="$(pearls)"
assert_contains "$out" "Open todos (2)" "bare pearls defaults to list"
assert_contains "$out" "Write docs" "bare pearls shows todo titles"
out="$(pearls --json)"
assert_contains "$out" '"open": [' "bare pearls --json uses list shape"

section "list --json (agent shape)"
out="$(pearls list --json)"
assert_contains "$out" '"assigned": []' "json list has empty assigned"
assert_contains "$out" '"open": [' "json list has open array"
assert_contains "$out" '"closed": []' "json list has empty closed"
# Body isn't part of the list payload (matches Pi tool shape).
assert_not_contains "$out" '"body"' "json list omits body field"

section "list --tag (tag filtering)"
# At this point: "Write docs" [docs, readme] and "Second task" [qa].
out="$(pearls list --tag docs)"
assert_contains "$out" "Write docs" "list --tag keeps the tagged todo"
assert_not_contains "$out" "Second task" "list --tag drops non-matching todos"

out="$(pearls list --tag docs --tag readme)"
assert_contains "$out" "Write docs" "list --tag several tags keeps a todo carrying all"
assert_not_contains "$out" "Second task" "list --tag several tags still drops non-matches"

out="$(pearls list --tag docs --tag qa)"
assert_not_contains "$out" "Write docs" "list --tag uses AND semantics (no todo has both)"

out="$(pearls list --tag docs --json)"
assert_contains "$out" '"title": "Write docs"' "list --tag works with --json"
assert_not_contains "$out" '"title": "Second task"' "list --tag --json drops non-matches"

# list-all includes closed todos, and the filter applies there too.
TAGFILTER_CLOSED_ID="$(pearls create 'Closed tagged fixture' --tag docs | extract_id)"
pearls close "$TAGFILTER_CLOSED_ID" >/dev/null
out="$(pearls list --tag docs)"
assert_not_contains "$out" "Closed tagged fixture" "list --tag keeps hiding closed todos"
out="$(pearls list-all --tag docs)"
assert_contains "$out" "Closed tagged fixture" "list-all --tag includes matching closed todos"
assert_not_contains "$out" "Second task" "list-all --tag drops non-matching todos"
out="$(pearls list-all --tag qa)"
assert_contains "$out" "Second task" "list-all --tag qa keeps the qa todo"
assert_not_contains "$out" "Closed tagged fixture" "list-all --tag qa drops the docs todo"
pearls delete "$TAGFILTER_CLOSED_ID" >/dev/null

section "list-tags"
out="$(pearls list-tags)"
assert_contains "$out" "   1 docs" "list-tags counts docs tag"
assert_contains "$out" "   1 qa" "list-tags counts qa tag"
assert_contains "$out" "   1 readme" "list-tags counts readme tag"

out="$(pearls tags --json)"
assert_contains "$out" '"tag": "docs"' "tags alias supports JSON output"
assert_contains "$out" '"count": 1' "list-tags JSON includes counts"

CLOSED_TAG_ID="$(pearls create 'Closed tagged fixture' --tag docs | extract_id)"
pearls close "$CLOSED_TAG_ID" >/dev/null
out="$(pearls list-tags)"
assert_contains "$out" "   1 docs" "list-tags excludes closed todos by default"
out="$(pearls list-tags --closed)"
assert_contains "$out" "   2 docs" "list-tags --closed includes closed todos"
pearls delete "$CLOSED_TAG_ID" >/dev/null

section "search (fuzzy)"
# Add an easily-matched third todo so search has something distinctive
# to filter on across id / title / tags.
pearls create "Wibble widget" --tag wibble >/dev/null

out="$(pearls search -f wibble)"
assert_contains "$out" "Wibble widget" "search -f finds by title"
assert_not_contains "$out" "Second task" "search excludes non-matches"

out="$(pearls search --fuzzy wibble)"
assert_contains "$out" "Wibble widget" "search --fuzzy long form works"

out="$(pearls search -f wibble --json)"
assert_contains "$out" '"title": "Wibble widget"' "search --json wraps matches in list shape"
assert_contains "$out" '"open": [' "search --json uses list shape"

# Close the wibble todo so we can test --closed behaviour.
WID="$(printf '%s' "$out" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
pearls close "TODO-$WID" >/dev/null

out="$(pearls search -f wibble)"
assert_not_contains "$out" "Wibble widget" "search excludes closed by default"

out="$(pearls search -f wibble --closed)"
assert_contains "$out" "Wibble widget" "search --closed includes closed todos"

# At-least-one-filter requirement and no-match behaviours.
assert_status 2 "search with no filters errors" pearls search
assert_status 2 "search rejects positional terms" pearls search wibble
out="$(pearls search -f no-such-todo-anywhere-12345)"
assert_eq "$out" "" "search with no matches prints nothing"

# Reopen so later sections don't trip over an unexpected closed todo.
pearls reopen "TODO-$WID" >/dev/null
pearls delete "TODO-$WID" >/dev/null

section "search (priority + child-of)"
# Build a small fixture: parent with two children at different priorities,
# plus an unrelated priority-0 todo.
PARENT_OUT="$(pearls create "Parent task" --json)"
PARENT_ID="$(printf '%s' "$PARENT_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

CHILD_A_OUT="$(pearls create "Child A" --priority 0 --parent "TODO-$PARENT_ID" --json)"
CHILD_A_ID="$(printf '%s' "$CHILD_A_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

CHILD_B_OUT="$(pearls create "Child B" --priority 3 --parent "TODO-$PARENT_ID" --json)"
CHILD_B_ID="$(printf '%s' "$CHILD_B_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

UNRELATED_OUT="$(pearls create "Unrelated p0" --priority 0 --json)"
UNRELATED_ID="$(printf '%s' "$UNRELATED_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

# -p filters by priority exactly.
out="$(pearls search -p 0)"
assert_contains "$out" "Child A" "search -p 0 includes priority-0 child"
assert_contains "$out" "Unrelated p0" "search -p 0 includes priority-0 sibling"
assert_not_contains "$out" "Child B" "search -p 0 excludes priority-3 child"
assert_not_contains "$out" "Parent task" "search -p 0 excludes todos with no priority"

out="$(pearls search --priority 3)"
assert_contains "$out" "Child B" "search --priority 3 includes priority-3 child"
assert_not_contains "$out" "Child A" "search --priority 3 excludes priority-0 child"

# -c filters by parent field.
out="$(pearls search -c "TODO-$PARENT_ID")"
assert_contains "$out" "Child A" "search -c finds child A"
assert_contains "$out" "Child B" "search -c finds child B"
assert_not_contains "$out" "Unrelated p0" "search -c excludes non-children"
assert_not_contains "$out" "Parent task" "search -c excludes the parent itself"

# Bare hex form also accepted.
out="$(pearls search --child-of "$PARENT_ID")"
assert_contains "$out" "Child A" "search --child-of accepts raw hex id"

# Combining -p and -c narrows further.
out="$(pearls search -p 0 -c "TODO-$PARENT_ID")"
assert_contains "$out" "Child A" "search -p + -c keeps matching child"
assert_not_contains "$out" "Child B" "search -p + -c filters out wrong priority"
assert_not_contains "$out" "Unrelated p0" "search -p + -c filters out wrong parent"

# Combining -f with -p.
out="$(pearls search -f Child -p 3)"
assert_contains "$out" "Child B" "search -f + -p includes the matching child"
assert_not_contains "$out" "Child A" "search -f + -p excludes wrong-priority match"

# Bad inputs.
assert_status 2 "search rejects bad priority" pearls search -p 5
assert_status 2 "search rejects malformed parent id" pearls search -c NOT-AN-ID

# Tidy up so later sections see the original todo set.
pearls delete "TODO-$CHILD_A_ID" >/dev/null
pearls delete "TODO-$CHILD_B_ID" >/dev/null
pearls delete "TODO-$UNRELATED_ID" >/dev/null
pearls delete "TODO-$PARENT_ID" >/dev/null

section "list ordering by priority"
# Build three todos at priorities 4, 0, and 2 in creation order; the list
# should re-order them ascending (0, 2, 4).
P4_OUT="$(pearls create "Prio four" --priority 4 --json)"
P4_ID="$(printf '%s' "$P4_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
P0_OUT="$(pearls create "Prio zero" --priority 0 --json)"
P0_ID="$(printf '%s' "$P0_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
P2_OUT="$(pearls create "Prio two" --priority 2 --json)"
P2_ID="$(printf '%s' "$P2_OUT" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

out="$(pearls list)"
# Within the open section, expect 0 < 2 < 4.
order="$(printf '%s\n' "$out" | awk '/^  T[0-9a-f]{8}/ { print }' | grep -oE 'Prio (zero|two|four)' | tr '\n' '|')"
assert_eq "$order" "Prio zero|Prio two|Prio four|" "list orders open todos by priority asc"

# Priority marker appears between the id and the title.
assert_contains "$out" "[P0] Prio zero" "list shows [P0] before priority-0 title"
assert_contains "$out" "[P4] Prio four" "list shows [P4] before priority-4 title"
assert_not_contains "$out" "[P] Second task" "no priority marker for unprioritised todos"

# Todos without priority fall after prioritised ones.
out="$(pearls list)"
no_prio_line=$(printf '%s\n' "$out" | awk '/Second task/ { print NR }')
prio_four_line=$(printf '%s\n' "$out" | awk '/Prio four/ { print NR }')
[[ -n "$no_prio_line" && -n "$prio_four_line" && "$no_prio_line" -gt "$prio_four_line" ]] \
	&& pass "no-priority todos sort after prioritised todos" \
	|| fail "no-priority todos sort after prioritised todos" \
		"no_prio_line=$no_prio_line prio_four_line=$prio_four_line"

# Tidy up.
pearls delete "TODO-$P0_ID" >/dev/null
pearls delete "TODO-$P2_ID" >/dev/null
pearls delete "TODO-$P4_ID" >/dev/null

section "list tie breakers for roots and siblings"
SORT_DIR="$WORK/sort-order"
mkdir -p "$SORT_DIR/archive"
sort_fixture() {
	local dir="$1" id="$2" title="$3" priority="$4" date="$5" status="$6" parent="${7:-}"
	{
		printf '%s\n' '---' "title: $title" "priority: $priority" \
			"created_at: ${date}T00:00:00Z" "status: $status"
		if [[ -n "$parent" ]]; then printf 'parent: "%s"\n' "$parent"; fi
		printf '%s\n' '---'
	} > "$dir/T$id-fixture.md"
}
sort_fixture "$SORT_DIR" e0000000 Epic 0 2026-01-01 open
for prefix in a b; do
	parent=""
	if [[ "$prefix" == b ]]; then parent=e0000000; fi
	while read -r suffix title priority date; do
		sort_fixture "$SORT_DIR" "$prefix$suffix" "$title" "$priority" "$date" open "$parent"
	done <<'EOF'
0000001 Alpha 1 2026-01-03
0000002 Alpha 1 2026-01-02
0000003 Alpha 1 2026-01-02
0000004 Zulu  1 2026-01-01
0000005 Zulu  0 2026-01-01
EOF
done
# The two closed siblings tie on everything but ID, and the lower ID
# starts out after the higher one when the archive is appended.
sort_fixture "$SORT_DIR" b0000007 Aardvark 0 2026-01-01 closed e0000000
sort_fixture "$SORT_DIR/archive" b0000006 Aardvark 0 2026-01-01 closed e0000000

out="$(PEARLS_DIR="$SORT_DIR" pearls list-all --archived)"
order="$(printf '%s\n' "$out" | grep -oE 'T[0-9a-f]{8}' | paste -sd ' ' -)"
assert_eq "$order" \
	"Te0000000 Tb0000005 Tb0000002 Tb0000003 Tb0000001 Tb0000004 Tb0000006 Tb0000007 Ta0000005 Ta0000002 Ta0000003 Ta0000001 Ta0000004" \
	"roots and siblings sort by priority, title, creation time, then ID; closed siblings go last"

out="$(PEARLS_DIR="$SORT_DIR" pearls list-all --archived --json)"
order="$(printf '%s\n' "$out" | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).open.map(t => t.id).join(" ")')"
assert_eq "$order" \
	"Te0000000 Ta0000005 Tb0000005 Ta0000002 Ta0000003 Tb0000002 Tb0000003 Ta0000001 Tb0000001 Ta0000004 Tb0000004" \
	"JSON open bucket uses the same keys without tree grouping"
order="$(printf '%s\n' "$out" | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).closed.map(t => t.id).join(" ")')"
assert_eq "$order" "Tb0000006 Tb0000007" "JSON closed bucket sorts active and archived pearls together"

section "colorized human output"
# These tests run piped (no tty), so the default must be plain text —
# the bytes agents parse stay identical to the uncolorized formatter.
out="$(pearls list)"
assert_not_contains "$out" "$(printf '\033')" "piped list has no ANSI escapes"

# FORCE_COLOR paints: yellow ids, colored priorities, dim metadata.
# A fresh P0 fixture (the earlier priority todos were tidied away).
PID0="$(pearls create 'Colourful fixture' --priority 0 | extract_id)"
colored="$(FORCE_COLOR=1 pearls list-all)"
assert_contains "$colored" "$(printf '\033[90mT')" "forced color grays ids"
assert_contains "$colored" "$(printf '\033[1;31m [P0]')" "P0 is bold red"
assert_contains "$colored" "$(printf '\033[93m [P?]')" "unset priority is warning yellow"
assert_eq "$(printf '%s' "$colored" | sed 's/\x1b\[[0-9;]*m//g')" "$(pearls list-all)" \
	"stripped colored output equals plain output"

# Closed pearls are muted: dim id, dim priority color, dim title.
CID="$(pearls create 'Colour me closed' --priority 2 | extract_id)"
pearls close "$CID" >/dev/null
colored="$(FORCE_COLOR=1 pearls list-all)"
assert_contains "$colored" "$(printf '\033[2;90mT%s' "$CID")" "closed pearl's id is dim gray"
assert_contains "$colored" "$(printf '\033[2;35m [P2]')" "closed pearl's priority is dimmed"
assert_contains "$colored" "$(printf '\033[2mColour me closed')" "closed pearl's title is dimmed"

# search and get honor colors too.
colored="$(FORCE_COLOR=1 pearls search -f 'Colour me' --closed)"
assert_contains "$colored" "$(printf '\033[2;90mT%s' "$CID")" "search dims closed results"
colored="$(FORCE_COLOR=1 pearls get "$CID")"
assert_contains "$colored" "$(printf '\033[2;35m2')" "get paints the priority value"
assert_contains "$colored" "$(printf 'status: \033[2mclosed')" "get dims a closed status"
pearls delete "TODO-$CID" >/dev/null

# Flag precedence: --no-color beats FORCE_COLOR; --color beats NO_COLOR.
out="$(FORCE_COLOR=1 pearls list --no-color)"
assert_not_contains "$out" "$(printf '\033')" "--no-color beats FORCE_COLOR"
out="$(NO_COLOR=1 pearls list --color)"
assert_contains "$out" "$(printf '\033[90mT')" "--color beats NO_COLOR"
pearls delete "TODO-$PID0" >/dev/null

section "pager"
# A fake less records what it receives and the env it saw. Named 'less'
# so the FRX default kicks in.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/less" <<EOF
#!/usr/bin/env bash
cat > "$WORK/paged.out"
printf '%s' "\${LESS:-unset}" > "$WORK/pager-less-env"
EOF
chmod +x "$WORK/bin/less"

# Piped output (as in this harness) never starts the pager, even with
# PEARLS_PAGER set — agents must always get the plain stream.
rm -f "$WORK/paged.out"
PEARLS_PAGER="$WORK/bin/less" pearls list >/dev/null
[[ ! -e "$WORK/paged.out" ]] \
	&& pass "pager not started when piped" || fail "pager not started when piped"

# With a pty (via script), the pager receives the full colored listing
# and the less-lookalike gets LESS=FRX (quit-if-one-screen etc.).
if command -v script >/dev/null 2>&1; then
	rm -f "$WORK/paged.out" "$WORK/pager-less-env"
	env -u LESS PEARLS_PAGER="$WORK/bin/less" \
		script -qec "$ROOT/pearls-dev list" /dev/null >/dev/null 2>&1 || true
	assert_contains "$(cat "$WORK/paged.out" 2>/dev/null)" "Open todos" \
		"pager receives list output on a TTY"
	assert_contains "$(cat "$WORK/paged.out" 2>/dev/null)" "$(printf '\033[')" \
		"pager receives colored output"
	assert_eq "$(cat "$WORK/pager-less-env" 2>/dev/null)" "FRX" \
		"less-lookalike pager gets LESS=FRX"

	# Existing LESS flags are merged with FRX.
	rm -f "$WORK/paged.out" "$WORK/pager-less-env"
	LESS=-R PEARLS_PAGER="$WORK/bin/less" \
		script -qec "$ROOT/pearls-dev list" /dev/null >/dev/null 2>&1 || true
	assert_eq "$(cat "$WORK/pager-less-env" 2>/dev/null)" "-RFX" \
		"user's LESS=-R gets FX merged in"

	# --json disables the pager even on a TTY.
	rm -f "$WORK/paged.out"
	env -u LESS PEARLS_PAGER="$WORK/bin/less" \
		script -qec "$ROOT/pearls-dev list --json" /dev/null >/dev/null 2>&1 || true
	[[ ! -e "$WORK/paged.out" ]] \
		&& pass "--json skips the pager on a TTY" || fail "--json skips the pager on a TTY"
else
	printf '  \033[2mskip\033[0m %s\n' "script(1) unavailable; pager-on-TTY tests skipped"
fi

section "get / show / path"
out="$(pearls get "TODO-$ID")"
assert_contains "$out" "T$ID" "get finds by TODO-<hex> (legacy input)"
assert_contains "$out" "Initial body." "get prints body"

out="$(pearls show "$ID")"
assert_contains "$out" "Initial body." "show accepts raw hex id"

out="$(pearls path "TODO-$ID")"
assert_eq "$out" "$FILE" "path prints absolute file path"

# Bad id is rejected.
assert_status 2 "get rejects bad id"  pearls get NOT-AN-ID
assert_status 1 "get reports missing" pearls get TODO-00000000

section "view (mdv)"
assert_status 2 "view rejects bad id"  pearls view NOT-AN-ID
assert_status 1 "view reports missing pearl"  pearls view TODO-00000000

# Stub mdv so the test doesn't need the real viewer (or a browser).
STUB_DIR="$WORK/stub"
mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/mdv" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${0%/*}/mdv-args"
exit "${MDV_STUB_STATUS:-0}"
STUB
chmod +x "$STUB_DIR/mdv"

OLD_PATH="$PATH"
export PATH="$STUB_DIR:$PATH"
assert_status 0 "view runs mdv and exits with its status (0)"  pearls view "$ID"
assert_eq "$(cat "$STUB_DIR/mdv-args")" "$FILE" \
	"view passes the pearl's file path to mdv"
export MDV_STUB_STATUS=7
assert_status 7 "view exits with mdv's status (7)"  pearls view "$ID"
unset MDV_STUB_STATUS
pearls view "$ID" 8080 -- -n >/dev/null 2>&1
assert_eq "$(cat "$STUB_DIR/mdv-args")" "$FILE 8080 -n" \
	"view passes extra args through to mdv"

# mdv is an alias for view
assert_status 2 "mdv alias rejects bad id"  pearls mdv NOT-AN-ID
assert_status 1 "mdv alias reports missing pearl"  pearls mdv TODO-00000000
assert_status 0 "mdv alias runs mdv and exits with its status (0)"  pearls mdv "$ID"
assert_eq "$(cat "$STUB_DIR/mdv-args")" "$FILE" \
	"mdv alias passes the pearl's file path to mdv"
export MDV_STUB_STATUS=7
assert_status 7 "mdv alias exits with mdv's status (7)"  pearls mdv "$ID"
unset MDV_STUB_STATUS
pearls mdv "$ID" 8080 -- -n >/dev/null 2>&1
assert_eq "$(cat "$STUB_DIR/mdv-args")" "$FILE 8080 -n" \
	"mdv alias passes extra args through to mdv"
export PATH="$OLD_PATH"

section "interactive edit"
cat > "$WORK/editor" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $# == 2 && $2 == "$EXPECTED_FILE" && -f "$EXPECTED_LOCK" ]]
printf '\nEdited with %s\n' "$1" >> "$2"
exit "${EDITOR_STATUS:-0}"
STUB
chmod +x "$WORK/editor"
for opt in default -i --interactive; do
	args=()
	[[ $opt == default ]] || args+=("$opt")
	EDITOR="'$WORK/editor' $opt" EXPECTED_FILE="$FILE" EXPECTED_LOCK="$PEARLS_DIR/$ID.lock" \
		pearls edit "${args[@]}" "T$ID"
	assert_contains "$(pearls get "$ID")" "Edited with $opt" "edit ($opt) saves to the pearl file"
done
EDITOR="sh -c 'exit 7'" assert_status 7 "edit propagates editor failure" pearls edit "$ID"
EDITOR="sh -c 'kill -TERM \$\$'" assert_status 143 "edit reports editor termination" pearls edit "$ID"
[[ ! -e "$PEARLS_DIR/$ID.lock" ]] && pass "editor failure releases lock" || fail "editor failure releases lock"
EDITOR=false assert_status 2 "edit rejects invalid id" pearls edit NOT-AN-ID
EDITOR=true assert_status 1 "edit rejects missing pearl" pearls edit T00000000
EDITOR=true assert_status 2 "interactive and update modes are mutually exclusive" pearls edit "$ID" -i --title oops
EDITOR=true assert_status 2 "interactive edit is not a JSON operation" pearls edit "$ID" --json

section "update (title + tags + body)"
out="$(pearls update "TODO-$ID" --title "Write better docs" --tag docs --tag urgent --body "Replaced body.")"
assert_contains "$out" "Write better docs" "update changed title"
assert_contains "$out" "[docs, urgent]" "update replaced tags"
assert_contains "$out" "Replaced body." "update replaced body"
assert_not_contains "$(cat "$FILE")" "Initial body." "update replaced body on disk"

section "update requires some field"
assert_status 2 "bare update errors" pearls update "TODO-$ID"

section "priority + parent fields"
out="$(pearls create "Child task" --priority 2 --parent "TODO-$ID" --json)"
assert_contains "$out" '"priority": 2' "create stores priority in JSON output"
assert_contains "$out" "\"parent\": \"$ID\"" "create stores parent in JSON output"
CHILD_ID="$(printf '%s' "$out" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
[[ ${#CHILD_ID} -eq 8 ]] && pass "child id parsed ($CHILD_ID)" || fail "child id parsed"

CHILD_FILE="$(pearls path "$CHILD_ID")"
assert_contains "$(cat "$CHILD_FILE")" "priority: 2" "front matter contains priority"
assert_contains "$(cat "$CHILD_FILE")" "parent: $ID" "front matter contains parent"

# Human output renders both new fields.
out="$(pearls get "TODO-$CHILD_ID")"
assert_contains "$out" "priority: 2" "get prints priority"
assert_contains "$out" "parent: T$ID" "get prints parent in T<hex> form"

# Update can change priority + parent.
out="$(pearls update "TODO-$CHILD_ID" --priority 0 --json)"
assert_contains "$out" '"priority": 0' "update changes priority"

# Bad priority is rejected.
assert_status 2 "priority out of range rejected" \
	pearls create "Bad" --priority 5
assert_status 2 "priority non-integer rejected" \
	pearls create "Bad" --priority abc

# Bad parent is rejected.
assert_status 2 "parent invalid id rejected" \
	pearls create "Bad" --parent NOT-AN-ID

# Clearing parent via empty string.
out="$(pearls update "TODO-$CHILD_ID" --parent "" --json)"
assert_not_contains "$out" '"parent"' "empty --parent clears the parent field"

# Tidy up so later sections see the same todo set as before.
pearls delete "TODO-$CHILD_ID" >/dev/null

section "append (--body, --stdin-body, --body-file)"
out="$(pearls append "TODO-$ID" --body "Appended via flag.")"
assert_contains "$out" "Appended via flag." "append via --body works"

out="$(printf 'Appended via stdin.\n' | pearls append "TODO-$ID" --stdin-body)"
assert_contains "$out" "Appended via stdin." "append via --stdin-body works"

tmpbody="$(mktemp)"
printf 'Appended from file.\n' > "$tmpbody"
out="$(pearls append "TODO-$ID" --body-file "$tmpbody")"
rm -f "$tmpbody"
assert_contains "$out" "Appended from file." "append via --body-file works"

assert_status 2 "empty append errors" pearls append "TODO-$ID"

section "claim / release with sessions"
out="$(pearls claim "TODO-$ID")"
assert_contains "$out" "(assigned: $PEARLS_SESSION)" "claim assigns current session"
# list should now show it in the "Assigned" section.
out="$(pearls list)"
assert_contains "$out" "Assigned todos (1)" "assigned count updated"

# A different session cannot claim without --force.
assert_status 1 "foreign claim blocked without --force" \
	env PEARLS_SESSION=someone-else "${PEARLS_CMD[@]}" claim "TODO-$ID"

# With --force it steals.
out="$(PEARLS_SESSION=someone-else "${PEARLS_CMD[@]}" claim "TODO-$ID" --force)"
assert_contains "$out" "(assigned: someone-else)" "claim --force steals"

# Releasing as the wrong session also requires --force.
assert_status 1 "foreign release blocked without --force" \
	"${PEARLS_CMD[@]}" release "TODO-$ID"

out="$(pearls release "TODO-$ID" --force)"
assert_not_contains "$out" "assigned:" "release --force clears assignment"

section "close / reopen"
out="$(pearls close "TODO-$ID")"
assert_contains "$out" "status: closed" "close sets status"
# `list` mirrors the Pi tool's `list` action: it only shows assigned + open
# (the closed section header still renders with count 0). Use `list-all`
# and `list-all --json` to see closed todos.
out="$(pearls list)"
assert_contains "$out" "Closed todos (0)" "list hides closed todos (Pi parity)"
out="$(pearls list-all)"
assert_contains "$out" "Closed todos (1)" "list-all includes closed todo"
out="$(pearls list-all --json)"
assert_contains "$out" '"status": "closed"' "list-all --json reflects closed"

out="$(pearls reopen "TODO-$ID")"
assert_contains "$out" "status: open" "reopen sets status"

section "closing an assigned todo clears assignment"
pearls claim "TODO-$ID" >/dev/null
pearls close "TODO-$ID" >/dev/null
out="$(pearls get "TODO-$ID")"
assert_not_contains "$out" "assigned:" "closing clears assignment"
pearls reopen "TODO-$ID" >/dev/null

section "--pearls-dir flag"
ALT="$WORK/alt-todos"
out="$(pearls --pearls-dir "$ALT" list)"
# formatTodoList() returns the string "No todos." for an empty set; it
# only renders the three-section layout when there's at least one todo.
assert_contains "$out" "No todos." "fresh --pearls-dir starts empty"
pearls --pearls-dir "$ALT" create "In alt dir" >/dev/null
alt_md_count=$(find "$ALT" -maxdepth 1 -name '*.md' -type f | wc -l | tr -d ' ')
assert_eq "$alt_md_count" "1" "--pearls-dir wrote exactly one .md into alt directory"

section "--todo-dir deprecated alias"
out="$(pearls --todo-dir "$ALT" list 2>&1)"
assert_contains "$out" "In alt dir" "--todo-dir still resolves the directory"
assert_contains "$out" "warning: --todo-dir is deprecated" "--todo-dir warns about deprecation"
out="$(pearls --todo-dir "$ALT" create "Second in alt dir" --json)"
alt_md_count=$(find "$ALT" -maxdepth 1 -name '*.md' -type f | wc -l | tr -d ' ')
assert_eq "$alt_md_count" "2" "--todo-dir still writes into alt directory"

section "delete"
out="$(pearls delete "TODO-$ID")"
assert_contains "$out" "Deleted T$ID" "delete prints confirmation"
[[ ! -f "$FILE" ]] && pass "file removed on delete" || fail "file removed on delete"
assert_status 1 "delete of missing errors" pearls delete "TODO-$ID"

section "CLI argument parsing"
# --version
out="$(pearls --version)"
[[ -n "$out" ]] && pass "--version prints something" || fail "--version prints something"
# `version` is an alias for --version
assert_eq "$(pearls version)" "$(pearls --version)" "version matches --version"

# -h is --help
out="$(pearls -h)"
assert_contains "$out" "pearls — agent-friendly todos" "-h prints help"

# -q suppresses output on delete
RT_ID="$(pearls create 'Quiet test' --json | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
out="$(pearls delete "TODO-$RT_ID" -q)"
assert_eq "$out" "" "-q suppresses delete output"

# Command aliases: new/add for create, edit for update, rm for delete, show for get
RT_ID="$(pearls new 'Alias new' --json | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
[[ ${#RT_ID} -eq 8 ]] && pass "'new' alias creates todo" || fail "'new' alias creates todo"

out="$(pearls add 'Alias add' --json)"
assert_contains "$out" '"title": "Alias add"' "'add' alias creates todo"
ADD_ID="$(printf '%s' "$out" | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

out="$(pearls edit "TODO-$RT_ID" --title 'Updated via edit' --json)"
assert_contains "$out" '"title": "Updated via edit"' "'edit' alias updates todo"

out="$(pearls show "TODO-$RT_ID")"
assert_contains "$out" "Updated via edit" "'show' alias gets todo"

pearls rm "TODO-$ADD_ID" >/dev/null
[[ ! -f "$WORK/todos/$ADD_ID.md" ]] && pass "'rm' alias deletes todo" || fail "'rm' alias deletes todo"

# --tag=key inline syntax
RT_ID="$(pearls create 'Tag eq test' --tag=eqtag --json | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
out="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$out" '"eqtag"' "--tag=value syntax accepted"
pearls delete "TODO-$RT_ID" >/dev/null

# --title flag (instead of positional)
RT_ID="$(pearls create --title 'Title from flag' --json | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
out="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$out" '"title": "Title from flag"' "--title flag works for create"
pearls delete "TODO-$RT_ID" >/dev/null

# --type memory
RT_ID="$(pearls create 'A memory' --type memory --json | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
out="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$out" '"type": "memory"' "--type memory sets type field"
assert_eq "$(basename "$(pearls path "$RT_ID")")" "M$RT_ID-a-memory.md" \
	"memory filename uses the M prefix"
assert_contains "$(pearls get "$RT_ID")" "M$RT_ID" "memory id displays with the M prefix"
assert_contains "$(pearls get "M$RT_ID")" "M$RT_ID" "M<hex> is accepted as input"
assert_contains "$(pearls get "T$RT_ID")" "M$RT_ID" "the wrong letter still resolves by hex"
assert_contains "$(pearls get "TODO-$RT_ID")" "M$RT_ID" "legacy TODO-<hex> input still resolves"
pearls delete "TODO-$RT_ID" >/dev/null

# Unknown short flag errors
assert_status 2 "unknown short flag errors" pearls -Z list

# Unknown command errors
assert_status 2 "unknown command errors" pearls nope

# -- separator stops flag parsing
RT_ID="$(pearls create --json -- --leading-dash-title | sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"
[[ -n "$RT_ID" ]] && pass "create accepts -- separator" || fail "create accepts -- separator"
pearls delete "TODO-$RT_ID" >/dev/null

section "create → list → get JSON round-trip"
# Create a fully-populated todo, then verify every field survives the
# round trip through list --json and get --json unchanged.
RT_ID="$(pearls create 'Round-trip task' --tag rt1 --tag rt2 --priority 1 --body 'RT body text' --json \
	| sed -n 's/.*"id": "[TM]\([a-f0-9]\{8\}\)".*/\1/p' | head -1)"

# Verify the create --json payload has all fields.
CREATE_JSON="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$CREATE_JSON" '"id": "T' "round-trip: id present"
assert_contains "$CREATE_JSON" '"title": "Round-trip task"' "round-trip: title matches"
assert_contains "$CREATE_JSON" '"rt1"' "round-trip: tag rt1 present"
assert_contains "$CREATE_JSON" '"rt2"' "round-trip: tag rt2 present"
assert_contains "$CREATE_JSON" '"priority": 1' "round-trip: priority matches"
assert_contains "$CREATE_JSON" '"status": "open"' "round-trip: status matches"
assert_contains "$CREATE_JSON" 'RT body text' "round-trip: body present"

# list --json should contain the same fields (minus body).
LIST_JSON="$(pearls list --json)"
assert_contains "$LIST_JSON" '"title": "Round-trip task"' "round-trip: list --json has title"
assert_contains "$LIST_JSON" '"priority": 1' "round-trip: list --json has priority"
assert_not_contains "$LIST_JSON" 'RT body text' "round-trip: list --json omits body"

# Update title + body, then get --json to verify persistence.
out="$(pearls update "TODO-$RT_ID" --title 'Updated RT' --body 'New body' --json)"
assert_contains "$out" '"title": "Updated RT"' "round-trip: update changes title in JSON"
GET_JSON="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$GET_JSON" '"title": "Updated RT"' "round-trip: updated title persists in get"
assert_contains "$GET_JSON" 'New body' "round-trip: updated body persists in get"

# Append adds to body without replacing.
out="$(pearls append "TODO-$RT_ID" --body 'Appended line')"
GET_JSON="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$GET_JSON" 'New body' "round-trip: original body preserved after append"
assert_contains "$GET_JSON" 'Appended line' "round-trip: appended content present"

# Close → reopen round-trip.
out="$(pearls close "TODO-$RT_ID" --json)"
assert_contains "$out" '"status": "closed"' "round-trip: close reflected in JSON"
GET_JSON="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$GET_JSON" '"status": "closed"' "round-trip: closed status persists in get"
assert_contains "$GET_JSON" '"closed_at"' "round-trip: closed_at set on close"

out="$(pearls reopen "TODO-$RT_ID" --json)"
assert_contains "$out" '"status": "open"' "round-trip: reopen reflected in JSON"

# Claim → release round-trip.
out="$(pearls claim "TODO-$RT_ID" --json)"
assert_contains "$out" '"assigned_to_session"' "round-trip: claim sets assigned_to_session"
GET_JSON="$(pearls get "TODO-$RT_ID" --json)"
assert_contains "$GET_JSON" '"assigned_to_session"' "round-trip: assignment persists in get"

out="$(pearls release "TODO-$RT_ID" --json)"
assert_not_contains "$out" '"assigned_to_session"' "round-trip: release clears assigned_to_session"

# Clean up.
pearls delete "TODO-$RT_ID" >/dev/null

section "closed children of an epic"
# A closed child must be hidden wherever a closed top-level pearl is
# hidden: `list` drops both, `list-all` shows both. Before this, the tree
# pulled closed children back in, so `list` printed "Closed todos (0)"
# directly above a closed child rendered under its epic.
EPIC_ID="$(pearls create 'Epic: ship the thing' | extract_id)"
KID_OPEN="$(pearls create 'Child stays open' --parent "$EPIC_ID" | extract_id)"
KID_SHUT="$(pearls create 'Child gets closed' --parent "$EPIC_ID" | extract_id)"
pearls close "$KID_SHUT" >/dev/null

out="$(pearls list)"
assert_contains "$out" "Epic: ship the thing" "list shows the epic"
assert_contains "$out" "Child stays open" "list shows the open child"
assert_not_contains "$out" "Child gets closed" "list hides the closed child"

out="$(pearls list-all)"
assert_contains "$out" "Child gets closed" "list-all shows the closed child"
# Nested under its epic, and only there — it used to appear a second time
# as a flat entry in the closed section.
kid_lines="$(printf '%s\n' "$out" | grep -c 'Child gets closed' || true)"
assert_eq "$kid_lines" "1" "list-all shows the closed child exactly once"
assert_contains "$out" "── T$KID_SHUT" "closed child is rendered nested"

# A closed child of a closed parent still nests, inside the closed section.
SHUT_EPIC="$(pearls create 'Epic that gets closed' | extract_id)"
SHUT_KID="$(pearls create 'Kid of closed epic' --parent "$SHUT_EPIC" | extract_id)"
pearls close "$SHUT_KID" >/dev/null
pearls close "$SHUT_EPIC" >/dev/null
out="$(pearls list-all)"
assert_contains "$out" "── T$SHUT_KID" "closed child nests under a closed parent"
kid_lines="$(printf '%s\n' "$out" | grep -c 'Kid of closed epic' || true)"
assert_eq "$kid_lines" "1" "closed child of a closed parent appears once"
pearls delete "$SHUT_KID" >/dev/null
pearls delete "$SHUT_EPIC" >/dev/null

# --json already excluded it; assert the two outputs agree.
out="$(pearls list --json)"
assert_not_contains "$out" "Child gets closed" "list --json hides the closed child"

pearls delete "$KID_SHUT" >/dev/null
pearls delete "$KID_OPEN" >/dev/null
pearls delete "$EPIC_ID" >/dev/null

section "filename slugs"
# Slug is derived from the title: lowercased, non-alphanumerics collapsed
# to '-', and only then truncated to 40 chars.
SLUG_ID="$(pearls create 'TUI: Ctrl+Shift+M toggle for memories in /pearls' | extract_id)"
assert_eq "$(basename "$(pearls path "$SLUG_ID")")" \
	"T$SLUG_ID-tui-ctrl-shift-m-toggle-for-memories-in.md" "long title is sanitised and cut to 40"

EMPTY_ID="$(pearls create '???' | extract_id)"
assert_eq "$(basename "$(pearls path "$EMPTY_ID")")" "T$EMPTY_ID-untitled.md" \
	"title with no usable characters falls back to 'untitled'"

# --slug overrides the title, and cannot escape the todos directory.
ESCAPE_ID="$(pearls create 'Some title' --slug '../../etc/passwd' | extract_id)"
assert_eq "$(basename "$(pearls path "$ESCAPE_ID")")" "T$ESCAPE_ID-etc-passwd.md" \
	"--slug is sanitised, no path traversal"
[[ -f "$WORK/todos/T$ESCAPE_ID-etc-passwd.md" ]] && pass "slugged file stays in the todos dir" \
	|| fail "slugged file stays in the todos dir"

section "rename policy"
RN_ID="$(pearls create 'Original title' | extract_id)"
pearls update "$RN_ID" --title 'Retitled entirely' --json >/dev/null
assert_eq "$(basename "$(pearls path "$RN_ID")")" "T$RN_ID-original-title.md" \
	"update --title does not rename the file"

pearls reslug "$RN_ID" >/dev/null
assert_eq "$(basename "$(pearls path "$RN_ID")")" "T$RN_ID-retitled-entirely.md" \
	"reslug re-derives the name from the title"

pearls update "$RN_ID" --slug 'hand picked' --json >/dev/null
assert_eq "$(basename "$(pearls path "$RN_ID")")" "T$RN_ID-hand-picked.md" \
	"update --slug renames the file"
assert_contains "$(pearls get "$RN_ID" --json)" '"slug": "hand-picked"' "slug persists in front matter"

section "legacy filenames and migration"
# A pearl written before the T<hex>-<slug> scheme must keep working.
cat > "$WORK/todos/deadbeef.md" <<'LEGACY'
{
  "id": "deadbeef",
  "title": "Legacy pearl",
  "tags": [],
  "status": "open",
  "created_at": "2026-01-01T00:00:00.000Z"
}

# Legacy pearl
LEGACY
assert_contains "$(pearls get TODO-deadbeef --json)" '"title": "Legacy pearl"' \
	"legacy <hex>.md is still readable"
assert_contains "$(pearls list)" "Legacy pearl" "legacy pearl appears in list"

out="$(pearls migrate-filenames --dry-run)"
assert_contains "$out" "deadbeef.md -> Tdeadbeef-legacy-pearl.md" "dry run reports the rename"
[[ -f "$WORK/todos/deadbeef.md" ]] && pass "dry run does not move anything" \
	|| fail "dry run does not move anything"

out="$(pearls migrate-filenames)"
assert_contains "$out" "deadbeef.md -> Tdeadbeef-legacy-pearl.md" "migration reports the rename"
[[ -f "$WORK/todos/Tdeadbeef-legacy-pearl.md" ]] && pass "legacy file renamed" || fail "legacy file renamed"
assert_contains "$(pearls get TODO-deadbeef --json)" '"title": "Legacy pearl"' \
	"id still resolves after migration"

out="$(pearls migrate-filenames)"
assert_contains "$out" "renamed 0 file(s)" "second migration run is a no-op"

section "memory filename prefix"
# Todos are T<hex>-<slug>.md, memories M<hex>-<slug>.md; the front matter
# type is what decides, the prefix letter follows it.
MEM_ID="$(pearls create 'Prefers tabs over spaces' --type memory | extract_id)"
TODO_ID="$(pearls create 'Ship the thing' | extract_id)"
assert_eq "$(basename "$(pearls path "$MEM_ID")")" "M$MEM_ID-prefers-tabs-over-spaces.md" \
	"new memory gets the M prefix"
assert_eq "$(basename "$(pearls path "$TODO_ID")")" "T$TODO_ID-ship-the-thing.md" \
	"new todo keeps the T prefix"

# A memory written before the M prefix existed is re-lettered by the
# migration, and stays resolvable throughout.
cat > "$WORK/todos/Tcafe1234-legacy-memory.md" <<'LEGACYMEM'
{
  "id": "cafe1234",
  "title": "Legacy memory",
  "tags": [],
  "status": "open",
  "created_at": "2026-01-01T00:00:00.000Z",
  "type": "memory",
  "slug": "legacy-memory"
}

# Legacy memory
LEGACYMEM
assert_contains "$(pearls get TODO-cafe1234 --json)" '"type": "memory"' \
	"T-prefixed memory is still readable"
out="$(pearls migrate-filenames --dry-run)"
assert_contains "$out" "Tcafe1234-legacy-memory.md -> Mcafe1234-legacy-memory.md" \
	"dry run reports the prefix change"
pearls migrate-filenames >/dev/null
assert_eq "$(basename "$(pearls path cafe1234)")" "Mcafe1234-legacy-memory.md" \
	"migration re-letters the memory"
assert_contains "$(pearls memories)" "Legacy memory" "re-lettered memory still lists as a memory"
assert_not_contains "$(pearls list)" "Legacy memory" "memories stay out of the todo list"
out="$(pearls migrate-filenames)"
assert_contains "$out" "renamed 0 file(s)" "prefix migration is idempotent"

# memories --tag filters the memory listing the same way list --tag does.
TAGGED_MEM_ID="$(pearls create 'Tagged memory fixture' --type memory --tag memtag | extract_id)"
out="$(pearls memories --tag memtag)"
assert_contains "$out" "Tagged memory fixture" "memories --tag keeps the tagged memory"
assert_not_contains "$out" "Legacy memory" "memories --tag drops untagged memories"
out="$(pearls memories --tag other)"
assert_not_contains "$out" "Tagged memory fixture" "memories --tag drops non-matching tags"
pearls delete "$TAGGED_MEM_ID" >/dev/null

section "legacy directory location (.pi/todos -> .pi/pearls)"
# Pearls used to live in .pi/todos; the walk-up search still finds one, and
# migrate-filenames moves it to .pi/pearls. These runs cannot use the
# PEARLS_DIR override (an explicit override never moves), so unset it and
# drive the CLI from a scratch project directory.
LEGACY_PROJ="$WORK/legacy-project"
mkdir -p "$LEGACY_PROJ/.pi/todos"
cat > "$LEGACY_PROJ/.pi/todos/Tfeed0001-stale-location.md" <<'LEGACYDIR'
{
  "id": "feed0001",
  "title": "Stale location",
  "tags": [],
  "status": "open",
  "created_at": "2026-01-01T00:00:00.000Z",
  "type": "todo",
  "slug": "stale-location"
}

# Stale location
LEGACYDIR
out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$LEGACY_PROJ/.pi/todos" "walk-up finds legacy .pi/todos"

out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-filenames --dry-run)"
assert_contains "$out" "would move directory" "dry run previews the directory move"
assert_contains "$out" ".pi/todos -> " "preview names both locations"
[[ -f "$LEGACY_PROJ/.pi/todos/Tfeed0001-stale-location.md" ]] && pass "dry run leaves the directory in place" \
	|| fail "dry run leaves the directory in place"

out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-filenames)"
assert_contains "$out" "moved directory" "migration reports the directory move"
[[ -f "$LEGACY_PROJ/.pi/pearls/Tfeed0001-stale-location.md" ]] && pass "pearl file moved along with the directory" \
	|| fail "pearl file moved along with the directory"
[[ ! -d "$LEGACY_PROJ/.pi/todos" ]] && pass "legacy .pi/todos is gone" || fail "legacy .pi/todos is gone"

out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$LEGACY_PROJ/.pi/pearls" "dir resolves to .pi/pearls after migration"
assert_contains "$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" list)" "Stale location" \
	"pearl is readable from the new location"
out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-filenames)"
assert_not_contains "$out" "moved directory" "directory move is not repeated on a second run"

# When both exist, .pi/pearls wins over a stale legacy .pi/todos sibling.
mkdir -p "$LEGACY_PROJ/.pi/todos"
out="$(cd "$LEGACY_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$LEGACY_PROJ/.pi/pearls" ".pi/pearls is preferred over .pi/todos"

section "migrate-dir (.pi/pearls -> pearls)"
# The canonical location is <root>/pearls; .pi/pearls is a legacy location
# still found by the walk-up search. migrate-dir moves it on demand —
# nothing ever moves automatically. These runs cannot use the PEARLS_DIR
# override (an explicit override never moves), so unset it and drive the
# CLI from a scratch project directory.
MD_PROJ="$WORK/migrate-dir-project"
mkdir -p "$MD_PROJ/.pi/pearls"
cat > "$MD_PROJ/.pi/pearls/Tbeef0002-hideout.md" <<'MDDIR'
---
id: beef0002
title: Hideout pearl
status: open
created_at: 2026-01-01T00:00:00Z
slug: hideout
---

# Hideout pearl
MDDIR

out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$MD_PROJ/.pi/pearls" "walk-up finds legacy .pi/pearls"

out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir --dry-run)"
assert_contains "$out" "would move directory" "dry run previews the move"
assert_contains "$out" ".pi/pearls -> " "preview names both locations"
[[ -f "$MD_PROJ/.pi/pearls/Tbeef0002-hideout.md" ]] && pass "dry run leaves the directory in place" \
	|| fail "dry run leaves the directory in place"

out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir)"
assert_contains "$out" "moved directory" "migration reports the move"
[[ -f "$MD_PROJ/pearls/Tbeef0002-hideout.md" ]] && pass "pearl file moved along with the directory" \
	|| fail "pearl file moved along with the directory"
[[ ! -d "$MD_PROJ/.pi/pearls" ]] && pass "legacy .pi/pearls is gone" || fail "legacy .pi/pearls is gone"

out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$MD_PROJ/pearls" "dir resolves to pearls after migration"
assert_contains "$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" list)" "Hideout pearl" \
	"pearl is readable from the new location"
out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir)"
assert_contains "$out" "nothing to do" "second run is a no-op"

# When both exist, pearls wins over a stale legacy .pi/pearls sibling.
mkdir -p "$MD_PROJ/.pi/pearls"
out="$(cd "$MD_PROJ" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" dir)"
assert_eq "$out" "$MD_PROJ/pearls" "pearls is preferred over .pi/pearls"

# A non-directory target is a hard error; nothing moves.
MD_COLL="$WORK/migrate-dir-collision"
mkdir -p "$MD_COLL/.pi/pearls"
touch "$MD_COLL/pearls"
out="$(cd "$MD_COLL" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir 2>&1)" || true
assert_contains "$out" "not a directory" "collision with a file errors"
got=0
(cd "$MD_COLL" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir) >/dev/null 2>&1 || got=$?
[[ "$got" -ne 0 ]] && pass "collision exits non-zero" || fail "collision exits non-zero"
[[ -d "$MD_COLL/.pi/pearls" ]] && pass "collision leaves the legacy directory in place" \
	|| fail "collision leaves the legacy directory in place"

# An explicit PEARLS_DIR override is never moved.
out="$(cd "$MD_COLL" && PEARLS_DIR="$MD_COLL/.pi/pearls" "${ABS_PEARLS_CMD[@]}" migrate-dir)"
assert_contains "$out" "never moved" "PEARLS_DIR override is a no-op"

# A legacy .pi/todos directory migrates straight to pearls/.
MD_OLD="$WORK/migrate-dir-old-todos"
mkdir -p "$MD_OLD/.pi/todos"
cat > "$MD_OLD/.pi/todos/Tcafe0004-pre-pi.md" <<'MDOLD'
---
id: cafe0004
title: Pre-pi pearl
status: open
created_at: 2026-01-01T00:00:00Z
slug: pre-pi
---

# Pre-pi pearl
MDOLD
out="$(cd "$MD_OLD" && env -u PEARLS_DIR "${ABS_PEARLS_CMD[@]}" migrate-dir)"
assert_contains "$out" ".pi/todos -> " "migration reports the .pi/todos hop"
[[ -f "$MD_OLD/pearls/Tcafe0004-pre-pi.md" ]] && pass ".pi/todos pearl lands in pearls/" \
	|| fail ".pi/todos pearl lands in pearls/"

section "no automatic archiving"
# Automatic GC was removed: nothing ever moves or vanishes on startup, no
# matter what settings.json says — legacy "gc"/"archive" keys are simply
# ignored, and "gcDays" survives as an alias for archiveDays. Retirement
# happens only when someone runs 'pearls archive'.
GCDIR="$WORK/gctodos"
mkdir -p "$GCDIR"
printf '{"gc": true, "gcDays": 30, "archive": false}\n' > "$GCDIR/settings.json"

# Closed long ago (aged by closed_at).
cat > "$GCDIR/Tcafe0001-retired.md" <<'OLD'
{
  "id": "cafe0001",
  "title": "Retired long ago",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "2020-02-01T00:00:00.000Z"
}
OLD
# Created long ago but closed recently -> not eligible even on demand
# (ages by closed_at).
cat > "$GCDIR/Tcafe0002-just-closed.md" <<NEW
{
  "id": "cafe0002",
  "title": "Closed just now",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
}
NEW
# Closed before closed_at existed -> falls back to created_at when retired.
cat > "$GCDIR/Tcafe0003-no-closed-at.md" <<'OLD'
{
  "id": "cafe0003",
  "title": "No closed_at",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z"
}
OLD
cat > "$GCDIR/Mcafe0005-retired-memory.md" <<'OLDMEM'
{
  "id": "cafe0005",
  "title": "Retired memory",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "2020-02-01T00:00:00.000Z",
  "type": "memory"
}
OLDMEM

pearls --pearls-dir "$GCDIR" list-all >/dev/null   # startup: must not archive
[[ -f "$GCDIR/Tcafe0001-retired.md" ]] && pass "old closed pearl survives startup" \
	|| fail "old closed pearl survives startup"
[[ -f "$GCDIR/Tcafe0002-just-closed.md" ]] && pass "recently closed pearl survives startup" \
	|| fail "recently closed pearl survives startup"
[[ -f "$GCDIR/Mcafe0005-retired-memory.md" ]] && pass "retired memory survives startup" \
	|| fail "retired memory survives startup"
[[ ! -d "$GCDIR/archive" ]] && pass "no archive directory is created" \
	|| fail "no archive directory is created"

# On demand, retirement still works over legacy settings, and the
# created_at fallback + M prefix behaviour carry over.
out="$(pearls --pearls-dir "$GCDIR" archive --days 0)"
[[ -f "$GCDIR/archive/Mcafe0005-retired-memory.md" ]] \
	&& pass "archived memory keeps its M prefix" || fail "archived memory keeps its M prefix"
[[ -f "$GCDIR/archive/Tcafe0003-no-closed-at.md" ]] \
	&& pass "missing closed_at falls back to created_at" \
	|| fail "missing closed_at falls back to created_at"
out="$(pearls --pearls-dir "$GCDIR" list-all)"
assert_not_contains "$out" "Retired long ago" "archived pearl is out of list-all"
out="$(pearls --pearls-dir "$GCDIR" list-all --archived)"
assert_contains "$out" "Retired long ago" "--archived brings it back"
assert_contains "$(pearls --pearls-dir "$GCDIR" get TODO-cafe0001 --json)" '"title": "Retired long ago"' \
	"archived pearl is still readable by id"

section "--no-gc (deprecated no-op)"
# The flag no longer does anything; it is still accepted so existing
# scripts keep working.
out="$(pearls --no-gc list)"
assert_contains "$out" "Open todos" "--no-gc is still accepted"

section "archive command"
# The only form of retirement: 'pearls archive' moves every pearl closed
# for N days into the archive, on demand. Legacy "gcDays" is the alias for
# archiveDays, so these settings give a 30-day threshold.
ARDIR="$WORK/archtodos"
mkdir -p "$ARDIR"
printf '{"gcDays": 30}\n' > "$ARDIR/settings.json"

cat > "$ARDIR/Tbeef0001-old-closed.md" <<'OLD'
{
  "id": "beef0001",
  "title": "Old closed",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "2020-02-01T00:00:00.000Z"
}
OLD
cat > "$ARDIR/Tbeef0002-fresh-closed.md" <<NEW
{
  "id": "beef0002",
  "title": "Freshly closed",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
}
NEW
cat > "$ARDIR/Tbeef0003-still-open.md" <<'OLD'
{
  "id": "beef0003",
  "title": "Old but open",
  "tags": [],
  "status": "open",
  "created_at": "2020-01-01T00:00:00.000Z"
}
OLD
cat > "$ARDIR/Tbeef0004-ten-days.md" <<NEW
{
  "id": "beef0004",
  "title": "Ten days closed",
  "tags": [],
  "status": "closed",
  "created_at": "2020-01-01T00:00:00.000Z",
  "closed_at": "$(date -u -d '10 days ago' +%Y-%m-%dT%H:%M:%S.000Z)"
}
NEW

# A plain startup (list) must never archive anything.
pearls --pearls-dir "$ARDIR" list >/dev/null
[[ -f "$ARDIR/Tbeef0001-old-closed.md" ]] \
	&& pass "startup never archives" \
	|| fail "startup never archives"

# --dry-run reports but does not move.
out="$(pearls --pearls-dir "$ARDIR" archive --dry-run)"
assert_contains "$out" "Tbeef0001" "dry run lists the eligible pearl"
assert_contains "$out" "would archive 1 pearl(s)" "dry run reports the count"
[[ -f "$ARDIR/Tbeef0001-old-closed.md" ]] \
	&& pass "dry run leaves files in place" \
	|| fail "dry run leaves files in place"

# For real: default threshold is archiveDays (legacy gcDays = 30), so only
# beef0001 goes.
out="$(pearls --pearls-dir "$ARDIR" archive)"
assert_contains "$out" "Tbeef0001" "archive lists what it archived"
[[ -f "$ARDIR/archive/Tbeef0001-old-closed.md" ]] \
	&& pass "archive moves the old closed pearl" \
	|| fail "archive moves the old closed pearl"
[[ -f "$ARDIR/Tbeef0002-fresh-closed.md" ]] \
	&& pass "recently closed pearl survives archive" \
	|| fail "recently closed pearl survives archive"
[[ -f "$ARDIR/Tbeef0003-still-open.md" ]] \
	&& pass "open pearl survives archive" \
	|| fail "open pearl survives archive"
[[ -f "$ARDIR/Tbeef0004-ten-days.md" ]] \
	&& pass "pearl closed 10 days survives archiveDays=30 threshold" \
	|| fail "pearl closed 10 days survives archiveDays=30 threshold"
assert_not_contains "$(pearls --pearls-dir "$ARDIR" list-all)" "Old closed" \
	"archived pearl drops out of list-all"
assert_contains "$(pearls --pearls-dir "$ARDIR" list-all --archived)" "Old closed" \
	"--archived brings it back"
assert_contains "$(pearls --pearls-dir "$ARDIR" get Tbeef0001 --json)" '"title": "Old closed"' \
	"archived pearl is still readable by id"

# --days overrides the threshold: 10-day-old pearl goes with --days 5.
out="$(pearls --pearls-dir "$ARDIR" archive --days 5 --json)"
assert_contains "$out" '"id": "beef0004"' "archive --json reports the archived pearl"
[[ -f "$ARDIR/archive/Tbeef0004-ten-days.md" ]] \
	&& pass "--days override archives younger pearls" \
	|| fail "--days override archives younger pearls"

# --days 0 archives everything closed, json shape and all.
out="$(pearls --pearls-dir "$ARDIR" archive --days 0 --json)"
assert_contains "$out" '"id": "beef0002"' "--days 0 archives all closed pearls"
[[ -f "$ARDIR/archive/Tbeef0002-fresh-closed.md" ]] \
	&& pass "freshly closed pearl archived with --days 0" \
	|| fail "freshly closed pearl archived with --days 0"
assert_not_contains "$(pearls --pearls-dir "$ARDIR" archive --json)" '"id":' \
	"nothing left to archive"

# No positional id: archive is bulk-only.
assert_status 2 "archive with an id argument exits 2" pearls --pearls-dir "$ARDIR" archive Tbeef0003
assert_status 2 "archive with a bad --days exits 2" pearls --pearls-dir "$ARDIR" archive --days -1


section "migrate-layout (legacy JSON -> YAML front matter)"
# migrate-layout bulk-converts legacy layouts — bare JSON at the top, or a
# JSON footer after a trailing --- — to the canonical YAML front matter.
# Legacy files are always readable, so the command is never required.
LAYOUT_ID="$(pearls create 'Migration target' --body 'Body line one' | extract_id)"
LAYOUT_FILE="$(pearls path "$LAYOUT_ID")"
assert_eq "$(head -c3 "$LAYOUT_FILE")" "---" "new files are already YAML front matter"

# Two legacy relics: bare-JSON-at-top and JSON footer.
cat > "$PEARLS_DIR/T0badf00d-old-fm.md" <<'OLDFM'
{
  "id": "0badf00d",
  "title": "Frontmatter relic",
  "tags": ["old"],
  "status": "open",
  "created_at": "2026-01-01T00:00:00.000Z",
  "priority": 2,
  "slug": "old-fm"
}

# Frontmatter relic

body of the relic
OLDFM
cat > "$PEARLS_DIR/T1facefee-old-footer.md" <<'OLDFF'
# Footer relic

footer body

---
{ "id": "1facefee", "title": "Footer relic", "tags": ["x"], "status": "open", "created_at": "2026-02-02T10:00:00.000Z", "slug": "old-footer" }
OLDFF
assert_contains "$(pearls get 0badf00d --json)" '"title": "Frontmatter relic"' \
	"legacy JSON-frontmatter file is readable"
assert_contains "$(pearls get 1facefee --json)" '"title": "Footer relic"' \
	"legacy JSON-footer file is readable"
assert_contains "$(pearls list)" "Frontmatter relic" "legacy files mix into list"

# A stale settings.json with the retired layout key gets pruned.
printf '{\n  "archiveDays": 30,\n  "layout": "footer"\n}\n' > "$PEARLS_DIR/settings.json"

out="$(pearls migrate-layout --dry-run)"
assert_contains "$out" "old-fm.md" "dry run lists the JSON-frontmatter relic"
assert_contains "$out" "old-footer.md" "dry run lists the JSON-footer relic"
assert_contains "$out" "would rewrite 2 file(s)" "dry run counts planned rewrites"
assert_contains "$out" "would remove the stale" "dry run reports the settings prune"
head -c3 "$PEARLS_DIR/T0badf00d-old-fm.md" | grep -q '{' \
	&& pass "dry run leaves files untouched" \
	|| fail "dry run leaves files untouched"
grep -q '"layout": "footer"' "$PEARLS_DIR/settings.json" \
	&& pass "dry run leaves settings.json untouched" \
	|| fail "dry run leaves settings.json untouched"

out="$(pearls migrate-layout)"
assert_contains "$out" "rewrote 2 file(s) to YAML front matter" "migration rewrites the legacy files"
assert_contains "$out" "already in YAML front matter" "migration reports untouched files"
assert_contains "$out" "removed the stale" "migration reports the settings prune"
assert_eq "$(head -c3 "$PEARLS_DIR/T0badf00d-old-fm.md")" "---" "frontmatter relic became YAML"
assert_eq "$(head -c3 "$PEARLS_DIR/T1facefee-old-footer.md")" "---" "footer relic became YAML"
assert_contains "$(cat "$PEARLS_DIR/T0badf00d-old-fm.md")" "title: Frontmatter relic" \
	"data survives the migration (title)"
assert_contains "$(cat "$PEARLS_DIR/T0badf00d-old-fm.md")" "tags: [old]" \
	"data survives the migration (tags)"
assert_contains "$(cat "$PEARLS_DIR/T0badf00d-old-fm.md")" "priority: 2" \
	"data survives the migration (priority)"
assert_contains "$(cat "$PEARLS_DIR/T0badf00d-old-fm.md")" "body of the relic" \
	"data survives the migration (body)"
assert_contains "$(cat "$PEARLS_DIR/T0badf00d-old-fm.md")" "created_at: 2026-01-01T00:00:00Z" \
	"migration normalises datetimes to Obsidian style"
assert_contains "$(pearls get 0badf00d --json)" '"title": "Frontmatter relic"' \
	"get still resolves after migration"
assert_not_contains "$(cat "$PEARLS_DIR/settings.json")" 'layout' \
	"settings.json no longer carries a layout key"

# Ordinary writes keep YAML front matter going forward.
pearls update "$LAYOUT_ID" --title 'Migration target renamed' >/dev/null
pearls append "$LAYOUT_ID" --body 'Body line two' >/dev/null
assert_eq "$(head -c3 "$LAYOUT_FILE")" "---" "update/append preserve YAML front matter"
assert_contains "$(pearls get "$LAYOUT_ID" --json)" 'Body line two' \
	"append lands in the body"

# A body that itself contains a --- line must not confuse the parser:
# the reader takes the first closing fence, writes keep the body intact.
printf 'intro\n\n---\n\nnot metadata\n' > "$WORK/weird-body.md"
WEIRD_ID="$(pearls create 'Weird dashes' --body-file "$WORK/weird-body.md" | extract_id)"
assert_contains "$(pearls get "$WEIRD_ID" --json)" 'not metadata' \
	"body containing --- stays intact"
assert_contains "$(cat "$(pearls path "$WEIRD_ID")")" 'not metadata' \
	"body containing --- survives on disk"

# A second run is a no-op.
out="$(pearls migrate-layout --dry-run)"
assert_contains "$out" "would rewrite 0 file(s)" "second layout migration is a no-op"
assert_contains "$(pearls migrate-layout --json)" '"settingsUpdated": false' \
	"--json reports settingsUpdated"

section "completions"
out="$(pearls completions zsh)"
assert_contains "$out" "#compdef pearls" "completions zsh prints a zsh completion script"
assert_contains "$out" "list-tags" "completions zsh includes list-tags"
assert_contains "$out" "migrate-dir" "completions zsh includes migrate-dir"
assert_contains "$out" "version" "completions zsh includes version"
assert_contains "$out" "mdv" "completions zsh includes mdv"
assert_contains "$out" "_pearls_ids" "completions zsh completes pearl ids"
out="$(pearls completions)"
assert_contains "$out" "#compdef pearls" "completions defaults to zsh"
assert_status 2 "completions for an unsupported shell exits 2" pearls completions bash
if command -v zsh >/dev/null 2>&1; then
	if pearls completions zsh | zsh -n >/dev/null 2>&1; then
		pass "emitted completion script passes zsh -n"
	else
		fail "emitted completion script passes zsh -n"
	fi
else
	printf '  \033[33mskip\033[0m zsh not installed; skipping syntax check\n'
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

TOTAL=$((PASS + FAIL))
printf '\n\033[1m%d/%d checks passed\033[0m\n' "$PASS" "$TOTAL"
if [[ "$FAIL" -gt 0 ]]; then
	printf '\033[31m%d failed\033[0m\n' "$FAIL" >&2
	exit 1
fi
