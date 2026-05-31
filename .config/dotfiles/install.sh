#!/bin/bash
set -euo pipefail

# -----------------------------------------------------------------------
# Configuration - edit these two values before running
# -----------------------------------------------------------------------
REPO_HTTPS_URL="https://github.com/Aki0x137/dotfiles.git"
DOT_DIR="$HOME/.dotfiles"
BACKUP_DIR="$HOME/.dotfiles-backup"

# Explicit dconf subtrees to restore. These were chosen to capture core GNOME
# preferences (keybindings, theme, extensions, mutter tiling, terminal profiles)
# while excluding transient state paths like recently-used files and window geometry
# that live elsewhere in the /org/ tree and should not be version-controlled.
DCONF_SUBTREES=(
    "/org/gnome/desktop/"
    "/org/gnome/shell/"
    "/org/gnome/mutter/"
    "/org/gnome/terminal/legacy/"
)

echo "Starting dotfiles installation..."

# -----------------------------------------------------------------------
# 1. System dependencies
# -----------------------------------------------------------------------
# libsecret provides git-credential-libsecret for keyring-backed HTTPS auth.
# dconf is the GNOME settings engine - required for dump/load operations.
sudo dnf install -y git zsh dconf libsecret

# -----------------------------------------------------------------------
# 2. Clone the bare repository
# -----------------------------------------------------------------------
if [ ! -d "$DOT_DIR" ]; then
    echo "Cloning bare repository..."
    git clone --bare "$REPO_HTTPS_URL" "$DOT_DIR"
fi

function dotfiles {
    git --git-dir="$DOT_DIR" --work-tree="$HOME" "$@"
}

# -----------------------------------------------------------------------
# 3. Local repo configuration
# -----------------------------------------------------------------------
# Absolute path is required on Fedora. The short form "libsecret" relies on
# git's internal command lookup, which is unreliable in systemd's clean exec
# environment and silently falls back to prompting - hanging headless jobs.
dotfiles config --local credential.helper "/usr/libexec/git-core/git-credential-libsecret"
dotfiles config --local status.showUntrackedFiles no

# STATEFUL SIDE EFFECT: These config entries live in ~/.dotfiles/config,
# which is the bare repo's local config file. It is NOT a tracked dotfile.
# If you delete and re-clone the bare repo without re-running this script,
# the credential helper and status settings will be lost.

# -----------------------------------------------------------------------
# 4. Checkout tracked files
# -----------------------------------------------------------------------
echo "Checking out configuration files..."

# mktemp with no arguments creates a private, mode-600 file under /tmp.
# Avoids the world-readable path used in earlier iterations.
CONFLICT_LOG=$(mktemp)

# Single trap covers all temp files. A second trap ... EXIT call in bash
# replaces the first - it does not append. Declare all temp files before
# this line if you add more.
trap 'rm -f "$CONFLICT_LOG"' EXIT

# Redirect both stdout AND stderr to the conflict log. Older git versions
# write the conflicting file list to stdout rather than stderr. Combining
# both streams is safe - grep filters by indentation pattern below.
if dotfiles checkout >"$CONFLICT_LOG" 2>&1; then
    echo "Checked out cleanly."
else
    echo "Backing up conflicting files..."

    # Process substitution (< <(...)) keeps the while loop in the current
    # shell - not a subshell - so set -e catches any mv failure immediately.
    # A pipe (... | while) would spawn a subshell and swallow exit codes.
    #
    # IFS= prevents word splitting on lines with leading whitespace.
    # sed strips leading whitespace safely for filenames with internal spaces.
    # xargs would split on any whitespace and corrupt such filenames.
    while IFS= read -r file; do
        clean_file=$(printf '%s' "$file" | sed 's/^[[:space:]]*//')
        [ -z "$clean_file" ] && continue

        echo "  Backing up: $clean_file"
        mkdir -p "$BACKUP_DIR/$(dirname "$clean_file")"

        if [ -e "$HOME/$clean_file" ]; then
            mv "$HOME/$clean_file" "$BACKUP_DIR/$clean_file"
        fi
    done < <(grep -E "^\s+" "$CONFLICT_LOG")

    # Second checkout attempt. If this fails, set -e aborts with a visible
    # non-zero exit rather than silently continuing in a broken state.
    dotfiles checkout
fi

dotfiles config --local status.showUntrackedFiles no

# -----------------------------------------------------------------------
# 5. Restore dconf settings
# -----------------------------------------------------------------------
# safe_name derivation: strip the trailing slash uniformly first, then
# replace all remaining slashes with dashes, then strip the leading dash.
# "/org/gnome/shell/" -> "org-gnome-shell"
# This must produce the same filename as the sync script - do not alter
# the sed pattern in one place without updating the other.
for path in "${DCONF_SUBTREES[@]}"; do
    normalized=$(printf '%s' "$path" | sed 's|/\+$||')
    safe_name=$(printf '%s' "$normalized" | sed 's|/|-|g; s|^-||')
    ini_file="$HOME/.config/dotfiles/${safe_name}.ini"

    # -s checks both existence and non-zero size. A file containing only a
    # bare [/] header (produced when a subtree was recently cleared) is
    # non-empty and will pass this check - see the known behaviour note below.
    if [ -s "$ini_file" ]; then
        echo "Loading dconf settings for $path..."
        # Normalize the trailing slash before passing to dconf load.
        # dconf load requires a trailing slash on the path argument.
        dconf load "${path%/}/" < "$ini_file"
    fi
done

echo "Done. Log out and back in for all GTK and shell changes to take effect."