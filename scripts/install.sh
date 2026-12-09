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
# Skills user directory, ~/.agents/skills/pearls, so agents such as Pi
# discover it in every project. Skip with --no-skill, or change the
# destination with PEARLS_SKILLS_DIR=<dir>.
#
# Usage:  scripts/install.sh [--no-skill]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

install_skill=1
for arg in "$@"; do
	case "$arg" in
		--no-skill) install_skill=0 ;;
		*)
			echo "pearls: unknown option '$arg' (usage: scripts/install.sh [--no-skill])" >&2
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

echo "==> Tip: run scripts/install-completions.sh for zsh completions."
