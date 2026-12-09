#!/usr/bin/env bash
# Install pearls globally for the current user — no root required.
#
# Builds this checkout and installs it into the user's npm prefix
# (nvm/npm-managed; `npm config get prefix`). If your prefix is
# system-owned (e.g. /usr/local), set a user prefix first:
#
#   npm config set prefix ~/.npm-global
#
# Also installs the bundled agent skill (skills/pearls) into the Agent
# Skills user directory, ~/.agents/skills/pearls, and the Pi extension
# (extensions/pearls.ts) into ~/.pi/agent/extensions/pearls/, where Pi
# auto-discovers both in every project. Skip either with --no-skill or
# --no-extension; change destinations with PEARLS_SKILLS_DIR=<dir> and
# PEARLS_EXTENSIONS_DIR=<dir>.
#
# Usage:  scripts/install.sh [--no-skill] [--no-extension]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

install_skill=1
install_extension=1
for arg in "$@"; do
	case "$arg" in
		--no-skill) install_skill=0 ;;
		--no-extension) install_extension=0 ;;
		*)
			echo "pearls: unknown option '$arg' (usage: scripts/install.sh [--no-skill] [--no-extension])" >&2
			exit 2
			;;
	esac
done

# --- prerequisites ----------------------------------------------------------

if ! command -v node >/dev/null 2>&1; then
	echo "pearls: node is required but not installed." >&2
	exit 1
fi
node_major="$(node -p 'process.versions.node.split(".")[0]')"
if (( node_major < 20 )); then
	echo "pearls: Node >= 20 required (found $(node --version))." >&2
	exit 1
fi
if ! command -v npm >/dev/null 2>&1; then
	echo "pearls: npm is required but not installed." >&2
	exit 1
fi

# Refuse to sudo: a system-owned prefix means the install would need root.
# Point users at a user prefix instead (see header comment).
prefix="$(npm config get prefix)"
if [[ ! -w "$prefix" ]]; then
	cat >&2 <<EOF
pearls: npm prefix '$prefix' is not writable by this user.

Install without root by setting a user prefix first:

  npm config set prefix ~/.npm-global
  export PATH="\$HOME/.npm-global/bin:\$PATH"   # add to your shell rc

then re-run scripts/install.sh.
EOF
	exit 1
fi

# --- build -------------------------------------------------------------------

echo "==> Installing dependencies"
npm install

echo "==> Building"
npm run build

echo "==> Installing into '$prefix' (user prefix, no sudo)"
npm install -g .

# --- verify ------------------------------------------------------------------

if [[ ! -x "$prefix/bin/pearls" ]]; then
	echo "pearls: install finished but '$prefix/bin/pearls' is missing." >&2
	exit 1
fi
version="$("$prefix/bin/pearls" --version)"
echo "==> Installed: $prefix/bin/pearls ($version)"

if ! command -v pearls >/dev/null 2>&1; then
	cat <<EOF
note: '$prefix/bin' is not on your PATH. Add:

  export PATH="$prefix/bin:\$PATH"

to your shell rc, or link it into a directory that already is.
EOF
fi

# --- agent skill ---------------------------------------------------------------

# Copy the skill rather than symlink: a symlink into this checkout breaks
# if the checkout moves or is deleted, and some agents only scan the
# directory shallowly. `cp -R` overwrites the files in place, so re-running
# the installer refreshes an existing copy.
if (( install_skill )); then
	skills_dir="${PEARLS_SKILLS_DIR:-$HOME/.agents/skills}"
	skill_src="$root/skills/pearls"
	if [[ ! -f "$skill_src/SKILL.md" ]]; then
		echo "pearls: skill not found at $skill_src (expected skills/pearls/SKILL.md)." >&2
		exit 1
	fi
	if [[ -e "$skills_dir/pearls" && ! -d "$skills_dir/pearls" ]]; then
		echo "pearls: '$skills_dir/pearls' exists but is not a directory; move it aside and re-run." >&2
		exit 1
	fi
	mkdir -p "$skills_dir"
	rm -rf "$skills_dir/pearls"
	cp -R "$skill_src" "$skills_dir/pearls"
	echo "==> Installed skill: $skills_dir/pearls/SKILL.md"
	echo "    (agents pick it up on next start; in Pi, run /reload)"
fi

# --- Pi extension --------------------------------------------------------------

# Pi auto-discovers ~/.pi/agent/extensions/pearls/package.json (via its
# `pi.extensions` field). The extension imports the `yaml` npm package, which
# Pi does not provide, so the install needs its own node_modules — hence a
# package directory rather than a loose .ts file. The manifest is generated
# here (not copied from the repo's package.json) so it declares only the one
# runtime dependency: the repo's peerDependencies use "*" and npm would
# otherwise fetch fresh copies of Pi's own packages, which must come from
# the host.
if (( install_extension )); then
	ext_src="$root/extensions/pearls.ts"
	if [[ ! -f "$ext_src" ]]; then
		echo "pearls: extension not found at $ext_src." >&2
		exit 1
	fi
	ext_dir="${PEARLS_EXTENSIONS_DIR:-${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions}/pearls"
	if [[ -e "$ext_dir" && ! -d "$ext_dir" ]]; then
		echo "pearls: '$ext_dir' exists but is not a directory; move it aside and re-run." >&2
		exit 1
	fi
	mkdir -p "$ext_dir"
	rm -rf "$ext_dir/pearls.ts" "$ext_dir/node_modules" "$ext_dir/package.json" "$ext_dir/package-lock.json"
	cp "$ext_src" "$ext_dir/pearls.ts"
	yaml_range="$(node -p "require('$root/package.json').dependencies.yaml")"
	cat > "$ext_dir/package.json" <<EOF
{
  "name": "pearls-extension",
  "version": "0.0.0",
  "private": true,
  "type": "module",
  "dependencies": {
    "yaml": "$yaml_range"
  },
  "pi": {
    "extensions": ["./pearls.ts"]
  }
}
EOF
	# Install only the declared runtime dependency (yaml). Pi itself supplies
	# everything else the extension imports.
	(
		cd "$ext_dir"
		npm install --omit=dev --no-audit --no-fund --package-lock-only --silent
		npm install --omit=dev --no-audit --no-fund --silent
	) || {
		echo "pearls: npm install failed for the extension at $ext_dir." >&2
		exit 1
	}
	if [[ ! -d "$ext_dir/node_modules/yaml" ]]; then
		echo "pearls: extension installed but 'yaml' is missing from $ext_dir/node_modules." >&2
		exit 1
	fi
	echo "==> Installed extension: $ext_dir/pearls.ts"
	echo "    (Pi auto-discovers it; run /reload or restart Pi)"
	if grep -q "pearls" "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/settings.json" 2>/dev/null; then
		cat <<EOF
note: ~/.pi/agent/settings.json still references pearls in 'packages'. That
would load the extension twice; remove the old entries with:

  pi remove <source>        # for each pearls entry; 'pi list' shows them
EOF
	fi
fi

echo "==> Tip: run scripts/install-completions.sh for zsh completions."
