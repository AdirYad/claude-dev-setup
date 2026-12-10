#!/usr/bin/env bash
#
# claude-dev-setup - macOS + Linux
#
# Installs git, Node.js LTS, Antigravity IDE, the Claude Code and Claude RTL
# Code extensions for Antigravity, and the Claude Code CLI.
#
# Re-running is safe: anything already installed is upgraded in place when an
# upgrade is available (brew / apt / dnf upgrade, claude update, extensions
# --force), otherwise it is left alone. PATH is always fixed so the tools work in a fresh terminal.
#
#   curl -fsSL https://raw.githubusercontent.com/AdirYad/claude-dev-setup/main/scripts/install.sh | bash
#
set -euo pipefail

# Keep apt/dpkg from launching interactive prompts (e.g. tzdata) that would read
# the script's stdin - important when run via `curl ... | bash`. Harmless on macOS.
export DEBIAN_FRONTEND=noninteractive

# --------------------------------------------------------------------------
# Constants
# --------------------------------------------------------------------------
EXT_CLAUDE_CODE="Anthropic.claude-code"
EXT_CLAUDE_RTL="AdirYad.claude-rtl-code"
RTL_VSIX_VERSION="1.0.11"
RTL_VSIX_URL="https://open-vsx.org/api/AdirYad/claude-rtl-code/${RTL_VSIX_VERSION}/file/AdirYad.claude-rtl-code-${RTL_VSIX_VERSION}.vsix"
CLAUDE_BIN_DIR="$HOME/.local/bin"

# Known-good "Antigravity IDE" build for the no-Homebrew fallback (brew gets
# newer). NOT the "Antigravity" hub app - that one ships no editor CLI.
ANTIGRAVITY_MAC_VER1="2.5.5"
ANTIGRAVITY_MAC_VER2="4923483625488384"

# Optional override: point at a downloaded Antigravity .deb to auto-install on Linux.
LINUX_ANTIGRAVITY_DEB_URL="${LINUX_ANTIGRAVITY_DEB_URL:-}"

# Internal/testing only flag.
DRY_RUN=false
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        *) ;;
    esac
    shift
done

# --------------------------------------------------------------------------
# Pretty output
# --------------------------------------------------------------------------
if [ -t 1 ]; then
    C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_GRAY=$'\033[90m'
    C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_RESET=$'\033[0m'
else
    C_CYAN=""; C_GREEN=""; C_GRAY=""; C_YELLOW=""; C_RED=""; C_RESET=""
fi
CHECK=$'\xe2\x9c\x93'   # check mark
CROSS=$'\xe2\x9c\x97'   # ballot x

banner() {
    local rule; rule="$(printf '\xe2\x94\x80%.0s' $(seq 1 52))"
    printf '\n  %sClaude Dev Setup%s\n' "$C_CYAN" "$C_RESET"
    printf '  %sGetting your computer ready to build with Claude%s\n' "$C_GRAY" "$C_RESET"
    printf '  %s%s%s\n\n' "$C_GRAY" "$rule" "$C_RESET"
}

rule_line() { printf '  %s%s%s\n' "$C_GRAY" "$(printf '\xe2\x94\x80%.0s' $(seq 1 52))" "$C_RESET"; }

# A finished checklist line: green check (or red cross) + name + soft description.
check_row() {
    local ok="$1" name="$2" desc="$3" mark color
    if [ "$ok" = 1 ]; then mark="$CHECK"; color="$C_GREEN"; else mark="$CROSS"; color="$C_RED"; fi
    printf '  %s%s%s  %-19s%s%s%s\n' "$color" "$mark" "$C_RESET" "$name" "$C_GRAY" "$desc" "$C_RESET"
}

note() { printf '  %s%s%s\n' "$C_YELLOW" "$1" "$C_RESET"; }

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------
has_command() { command -v "$1" >/dev/null 2>&1; }

# True only if git can actually run. On macOS the bare /usr/bin/git is a stub
# that does nothing (and pops a GUI dialog) until the Command Line Tools are
# installed, so treat that case as "not callable" to avoid a false positive and
# an unwanted popup.
git_callable() {
    if [ "$OS" = mac ] && [ "$(command -v git 2>/dev/null)" = /usr/bin/git ] \
        && ! xcode-select -p >/dev/null 2>&1; then
        return 1
    fi
    has_command git && git --version >/dev/null 2>&1
}

# Run a command with root privileges: directly when already root, via sudo
# otherwise (credentials are pre-authorized once in main).
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif has_command sudo; then
        sudo "$@"
    else
        return 1
    fi
}

# Run a command behind a clean inline spinner, hiding its output. In a real
# terminal we capture output and animate; otherwise (CI/logs) we run it plainly
# so the output stays visible. Always returns 0 - the final checklist is the
# source of truth for what actually succeeded.
run_quiet() {
    local label="$1"; shift
    $DRY_RUN && return 0
    if [ -t 1 ]; then
        local log; log="$(mktemp)"
        ( "$@" >"$log" 2>&1 ) &
        local pid=$! frames="|/-\\" i=0
        while kill -0 "$pid" 2>/dev/null; do
            printf '\r  %s  %s   ' "${frames:$((i % 4)):1}" "$label"
            i=$((i + 1)); sleep 0.12
        done
        # Keep the output of a failed step so a screenshot can tell us why.
        if wait "$pid" 2>/dev/null; then rm -f "$log"
        else printf '\r  %s%s%s  %s  %s(details: %s)%s\n' "$C_GREEN" "$CHECK" "$C_RESET" "$label" "$C_GRAY" "$log" "$C_RESET"; return 0; fi
        printf '\r  %s%s%s  %s\n' "$C_GREEN" "$CHECK" "$C_RESET" "$label"
    else
        # No terminal (CI, logs): keep quiet unless the step fails.
        local log; log="$(mktemp)"
        "$@" >"$log" 2>&1 || { printf '  (%s failed, last output:)\n' "$label"; tail -n 8 "$log" | sed 's/^/    /'; }
        rm -f "$log"
        printf '  %s%s%s  %s\n' "$C_GREEN" "$CHECK" "$C_RESET" "$label"
    fi
    return 0
}

OS=""
detect_os() {
    case "$(uname -s)" in
        Darwin) OS="mac" ;;
        Linux) OS="linux" ;;
        *) note "Sorry, this only supports macOS and Linux."; exit 1 ;;
    esac
}

PKG=""
detect_linux_pkg() {
    for p in apt-get dnf yum pacman zypper apk; do
        if has_command "$p"; then PKG="$p"; return 0; fi
    done
    PKG=""
}

# Ask for the password once up front (so the spinner never hides a sudo prompt),
# then keep the credentials warm in the background during the install.
SUDO_KEEPALIVE_PID=""
ensure_sudo() {
    $DRY_RUN && return 0
    [ "$(id -u)" -eq 0 ] && return 0
    has_command sudo || return 0
    [ "$OS" = mac ] && has_command brew && return 0   # brew needs no sudo
    # Read the password from the real terminal, never from the script that is
    # being piped into bash (curl ... | bash). Without a terminal we cannot
    # prompt, so skip pre-auth and let individual steps handle it.
    if [ -e /dev/tty ]; then
        note "You may be asked for your password to install software."
        { sudo -v; } </dev/tty 2>/dev/null || true
    fi
    # Keep credentials warm in the background, fully detached from the terminal
    # and the pipe so it can neither print nor consume the script.
    ( while true; do sudo -n true 2>/dev/null || exit; sleep 50; done ) </dev/null >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
}

# Quietly make sure a directory is on PATH (session + shell rc), once.
persist_path() {
    local dir="$1" rc
    [ -z "$dir" ] && return 0
    $DRY_RUN && return 0
    local files=()
    case "${SHELL:-}" in
        *zsh) files+=("$HOME/.zshrc") ;;
        *bash) files+=("$HOME/.bashrc") ;;
    esac
    files+=("$HOME/.profile")
    for rc in "${files[@]}"; do
        [ -f "$rc" ] || touch "$rc"
        if ! grep -qF "$dir" "$rc" 2>/dev/null; then
            # $PATH is written literally on purpose: it must expand at shell
            # startup, not now.
            # shellcheck disable=SC2016
            printf '\n# claude-dev-setup\nexport PATH="%s:$PATH"\n' "$dir" >> "$rc"
        fi
    done
    case ":$PATH:" in *":$dir:"*) ;; *) PATH="$dir:$PATH"; export PATH ;; esac
}

pkg_install() {
    local pkg="$1"
    case "$PKG" in
        apt-get) as_root apt-get install -y "$pkg" ;;
        dnf) as_root dnf install -y "$pkg" ;;
        yum) as_root yum install -y "$pkg" ;;
        pacman) as_root pacman -S --needed --noconfirm "$pkg" ;;
        zypper) as_root zypper install -y "$pkg" ;;
        apk) as_root apk add "$pkg" ;;
        *) return 1 ;;
    esac
}

# Upgrade one package only if it is installed and the distro has a newer one.
# ponytail: pacman skipped on purpose - single-package upgrades are a partial
# upgrade, which Arch does not support; Arch users run `pacman -Syu` themselves.
pkg_upgrade() {
    local pkg="$1"
    case "$PKG" in
        apt-get) as_root apt-get update -qq || true; as_root apt-get install -y --only-upgrade "$pkg" ;;
        dnf) as_root dnf upgrade -y "$pkg" ;;
        yum) as_root yum update -y "$pkg" ;;
        zypper) as_root zypper update -y "$pkg" ;;
        apk) as_root apk upgrade "$pkg" ;;
        *) return 0 ;;
    esac
}

# --------------------------------------------------------------------------
# git
# --------------------------------------------------------------------------
# Trigger Apple's Command Line Tools GUI installer (the supported no-Homebrew way
# to get git on macOS) and wait, up to ~10 min, for it to finish.
install_git_mac_clt() {
    xcode-select --install >/dev/null 2>&1 || true
    local waited=0
    until xcode-select -p >/dev/null 2>&1; do
        sleep 5; waited=$((waited + 5))
        [ "$waited" -ge 600 ] && return 1
    done
}

install_git() {
    if [ "$OS" = mac ]; then
        if git_callable; then
            # Apple's git updates with macOS itself; only brew's git is ours to upgrade.
            has_command brew && brew list git >/dev/null 2>&1 && run_quiet "Checking Git" brew upgrade git
            return 0
        fi
        if has_command brew; then run_quiet "Installing Git" brew install git; return 0; fi
        note 'A macOS window will open. Click "Install" to add Apple developer tools (these include Git).'
        run_quiet "Installing Git (Apple developer tools)" install_git_mac_clt
        return 0
    fi
    # Linux
    if has_command git; then run_quiet "Checking Git" pkg_upgrade git; return 0; fi
    run_quiet "Installing Git" pkg_install git
}

# --------------------------------------------------------------------------
# Node.js LTS
# --------------------------------------------------------------------------
latest_node_lts() {
    curl -fsSL https://nodejs.org/dist/index.json \
        | tr -d ' ' | tr '{' '\n' \
        | grep '"lts":"' | grep -v '"lts":false' \
        | head -1 | sed -E 's/.*"version":"(v[0-9.]+)".*/\1/'
}

install_node_mac_pkg() {
    local ver arch pkg
    ver="$(latest_node_lts)"
    [ -z "$ver" ] && return 1
    pkg="$(mktemp -d)/node-${ver}.pkg"
    arch="$(uname -m)"; : "$arch"
    curl -fsSL "https://nodejs.org/dist/${ver}/node-${ver}.pkg" -o "$pkg"
    as_root installer -pkg "$pkg" -target /
}

install_node_nodesource() {
    local setup_url="$1" setup
    setup="$(mktemp -d)/nodesource_setup.sh"
    curl -fsSL "$setup_url" -o "$setup"
    as_root bash "$setup"
    as_root "$PKG" install -y nodejs
}

install_node() {
    if has_command node; then
        if [ "$OS" = linux ]; then run_quiet "Checking Node.js" pkg_upgrade nodejs
        elif has_command brew && brew list node >/dev/null 2>&1; then run_quiet "Checking Node.js" brew upgrade node
        # Node's own .pkg lives in /usr/local/bin; re-run it when a newer LTS is out.
        # Anything else (nvm, fnm, volta) is the user's to manage.
        elif [ "$(command -v node)" = /usr/local/bin/node ] && ! $DRY_RUN; then
            local latest; latest="$(latest_node_lts 2>/dev/null || true)"
            if [ -n "$latest" ] && [ "$latest" != "$(node --version 2>/dev/null)" ]; then
                run_quiet "Updating Node.js" install_node_mac_pkg
            fi
        fi
        return 0
    fi
    if [ "$OS" = mac ]; then
        if has_command brew; then run_quiet "Installing Node.js" brew install node
        else run_quiet "Installing Node.js" install_node_mac_pkg; fi
    else
        case "$PKG" in
            apt-get) run_quiet "Installing Node.js" install_node_nodesource 'https://deb.nodesource.com/setup_lts.x' ;;
            dnf|yum) run_quiet "Installing Node.js" install_node_nodesource 'https://rpm.nodesource.com/setup_lts.x' ;;
            pacman) run_quiet "Installing Node.js" bash -c 'pkg_install nodejs && pkg_install npm' ;;
            zypper) run_quiet "Installing Node.js" pkg_install nodejs ;;
            apk) run_quiet "Installing Node.js" bash -c 'pkg_install nodejs && pkg_install npm' ;;
        esac
    fi
}

# --------------------------------------------------------------------------
# Antigravity IDE
# --------------------------------------------------------------------------
# The editor is "Antigravity IDE" (CLI: antigravity-ide). Plain "Antigravity"
# is the separate Agent Manager hub; its older CLI is kept as a fallback.
find_antigravity_cli() {
    if has_command antigravity-ide; then command -v antigravity-ide; return 0; fi
    if has_command antigravity; then command -v antigravity; return 0; fi
    local c
    for c in \
        "/Applications/Antigravity IDE.app/Contents/Resources/app/bin/antigravity-ide" \
        "$HOME/Applications/Antigravity IDE.app/Contents/Resources/app/bin/antigravity-ide" \
        "/usr/share/antigravity-ide/bin/antigravity-ide" \
        "/usr/bin/antigravity-ide" \
        "/opt/antigravity-ide/bin/antigravity-ide" \
        "/Applications/Antigravity.app/Contents/Resources/app/bin/antigravity" \
        "/usr/share/antigravity/bin/antigravity" \
        "/usr/bin/antigravity" \
        "/opt/antigravity/bin/antigravity" \
        "$HOME/.local/share/antigravity/bin/antigravity"; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    return 1
}

# hdiutil attach fails now and then ("Resource busy"), so try a few times.
install_antigravity_mac_dmg() {
    local i
    for i in 1 2 3; do
        install_antigravity_mac_dmg_once && find_antigravity_cli >/dev/null 2>&1 && return 0
        sleep 5
    done
    return 1
}

install_antigravity_mac_dmg_once() {
    local arch url dmg vol
    arch="$(uname -m)"
    case "$arch" in arm64) arch="arm" ;; x86_64) arch="x64" ;; esac
    url="https://edgedl.me.gvt1.com/edgedl/release2/j0qc3/antigravity/stable/${ANTIGRAVITY_MAC_VER1}-${ANTIGRAVITY_MAC_VER2}/darwin-${arch}/Antigravity%20IDE.dmg"
    dmg="$(mktemp -d)/AntigravityIDE.dmg"
    curl -fsSL --retry 3 "$url" -o "$dmg" || return 1
    # Mount at a path we choose: "-quiet" closes hdiutil's stdout, so the mount
    # table can't be parsed from it (that silently broke every no-brew install).
    vol="$(mktemp -d)"
    hdiutil attach "$dmg" -nobrowse -quiet -mountpoint "$vol" || return 1
    cp -R "$vol/Antigravity IDE.app" /Applications/ 2>/dev/null || as_root cp -R "$vol/Antigravity IDE.app" /Applications/
    hdiutil detach "$vol" -quiet || true
}

install_antigravity_deb() {
    local deb
    deb="$(mktemp -d)/antigravity.deb"
    curl -fsSL "$LINUX_ANTIGRAVITY_DEB_URL" -o "$deb"
    as_root dpkg -i "$deb" || as_root apt-get install -f -y
}

install_antigravity() {
    if find_antigravity_cli >/dev/null 2>&1; then
        [ "$OS" = mac ] && has_command brew && brew list --cask antigravity-ide >/dev/null 2>&1 && run_quiet "Checking Antigravity" brew upgrade --cask antigravity-ide
        return 0
    fi
    if [ "$OS" = mac ]; then
        if has_command brew; then run_quiet "Installing Antigravity" brew install --cask antigravity-ide
        else run_quiet "Installing Antigravity" install_antigravity_mac_dmg; fi
    else
        if [ -n "$LINUX_ANTIGRAVITY_DEB_URL" ] && [ "$PKG" = "apt-get" ]; then
            run_quiet "Installing Antigravity" install_antigravity_deb
        fi
        # Otherwise Antigravity is left for the user to install (see final note).
    fi
}

# --------------------------------------------------------------------------
# Extensions
# --------------------------------------------------------------------------
# Antigravity's CLI prints a harmless analytics warning to stderr; its real
# output goes to stdout. Drop stderr to read the clean list of extension ids.
antigravity_extensions() {
    local cli="$1"
    [ -z "$cli" ] && return 0
    "$cli" --list-extensions 2>/dev/null | tr '[:upper:]' '[:lower:]'
}

ext_is_installed() {
    local cli="$1" id_lc="$2"
    antigravity_extensions "$cli" | grep -qx "$id_lc"
}

# Always run: "--install-extension <id> --force" updates an installed extension
# to the newest version and is a no-op ("already installed") when it is current.
install_one_extension() {
    local ext_id="$1" cli="$2" vsix_url="$3" id_lc out
    id_lc="$(printf '%s' "$ext_id" | tr '[:upper:]' '[:lower:]')"
    # Judge by the text, not the exit code (the CLI can fail on an analytics
    # warning after installing). "already installed" must count too, or the
    # pinned VSIX below would downgrade a newer copy.
    out="$("$cli" --install-extension "$ext_id" --force 2>&1 || true)"
    printf '%s' "$out" | grep -qiE 'successfully installed|already installed' && return 0
    ext_is_installed "$cli" "$id_lc" && return 0
    if [ -n "$vsix_url" ]; then
        local vsix; vsix="$(mktemp -d)/ext.vsix"
        if curl -fsSL "$vsix_url" -o "$vsix" 2>/dev/null; then
            "$cli" --install-extension "$vsix" --force >/dev/null 2>&1 || true
        fi
    fi
}

setup_extensions() {
    local cli="$1"
    install_one_extension "$EXT_CLAUDE_CODE" "$cli" ""
    install_one_extension "$EXT_CLAUDE_RTL" "$cli" "$RTL_VSIX_URL"
}

install_extensions() {
    $DRY_RUN && return 0
    local cli
    cli="$(find_antigravity_cli 2>/dev/null || true)"
    [ -z "$cli" ] && return 0
    run_quiet "Adding or updating editor extensions" setup_extensions "$cli"
}

# --------------------------------------------------------------------------
# Claude Code CLI
# --------------------------------------------------------------------------
claude_install_cmd() { curl -fsSL https://claude.ai/install.sh | bash; }

install_claude_cli() {
    if has_command claude || [ -x "$CLAUDE_BIN_DIR/claude" ]; then
        # Full path: ~/.local/bin may not be on PATH yet in this shell.
        run_quiet "Checking Claude" "$(command -v claude || echo "$CLAUDE_BIN_DIR/claude")" update
        persist_path "$CLAUDE_BIN_DIR"
        return 0
    fi
    run_quiet "Installing Claude" claude_install_cmd
    persist_path "$CLAUDE_BIN_DIR"
    $DRY_RUN && return 0
    [ -x "$CLAUDE_BIN_DIR/claude" ] && return 0
    # claude.ai can be unreachable (network filter, VPN, region). npm reaches a
    # different host; --prefix ~/.local puts the binary in ~/.local/bin, no sudo.
    has_command npm || return 0
    run_quiet "Installing Claude (npm)" npm install -g --prefix "$HOME/.local" @anthropic-ai/claude-code
}

# --------------------------------------------------------------------------
# Results checklist (with versions)
# --------------------------------------------------------------------------
detail() {
    # detail <ok 0|1> <version>
    if [ "$1" = 1 ]; then
        if [ -n "$2" ]; then printf '%s' "$2"; else printf 'installed'; fi
    else
        printf 'not found'
    fi
}

# Collect every tool's version into a file (so one spinner can cover the wait).
gather_versions() {
    local cli="$1" out="$2"
    {
        if git_callable; then printf 'GIT=%s\n' "$(git --version 2>/dev/null | head -1)"; else printf 'GIT=\n'; fi
        printf 'NODE=%s\n' "$(node --version 2>/dev/null | head -1)"
        printf 'CLAUDE=%s\n' "$( { claude --version 2>/dev/null || "$CLAUDE_BIN_DIR/claude" --version 2>/dev/null; } | head -1)"
        if [ -n "$cli" ]; then
            printf 'AG=%s\n' "$("$cli" --version 2>/dev/null | head -1)"
            "$cli" --list-extensions --show-versions 2>/dev/null
        fi
    } >"$out" 2>/dev/null
}

show_results() {
    local cli vfile
    cli="$(find_antigravity_cli 2>/dev/null || true)"
    vfile="$(mktemp)"
    if $DRY_RUN; then gather_versions "$cli" "$vfile"
    else run_quiet "Checking everything is in place" gather_versions "$cli" "$vfile"; fi

    local git_v node_v claude_v ag_v code_v rtl_v
    git_v="$(sed -n 's/^GIT=//p' "$vfile" | sed 's/^git version //')"
    node_v="$(sed -n 's/^NODE=//p' "$vfile")"
    claude_v="$(sed -n 's/^CLAUDE=//p' "$vfile" | awk '{print $1}')"
    # "--version" prints the VS Code engine (1.107.0); the product version
    # (2.10.0) is ideVersion in product.json (mac: app/, linux: resources/app/).
    ag_v=""
    if [ -n "$cli" ]; then
        local d; d="$(dirname "$(dirname "$(readlink -f "$cli" 2>/dev/null || echo "$cli")")")"
        ag_v="$(cat "$d/product.json" "$d/resources/app/product.json" 2>/dev/null | grep -o '"ideVersion": *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')" || true
    fi
    [ -z "$ag_v" ] && ag_v="$(sed -n 's/^AG=//p' "$vfile" | awk '{print $1}')"
    code_v="$(grep -iE 'anthropic\.claude-code@' "$vfile" | head -1 | sed 's/.*@//')" || true
    rtl_v="$(grep -iE 'adiryad\.claude-rtl-code@' "$vfile" | head -1 | sed 's/.*@//')" || true
    rm -f "$vfile"

    local ok_git=0 ok_node=0 ok_claude=0 ok_ag=0 ok_code=0 ok_rtl=0
    [ -n "$git_v" ] && ok_git=1
    [ -n "$node_v" ] && ok_node=1
    [ -n "$claude_v" ] && ok_claude=1
    [ -n "$cli" ] && ok_ag=1
    [ -n "$code_v" ] && ok_code=1
    [ -n "$rtl_v" ] && ok_rtl=1

    echo
    printf '  %sInstalled and ready%s\n' "$C_CYAN" "$C_RESET"
    rule_line
    check_row "$ok_git" "Git" "$(detail "$ok_git" "$git_v")"
    check_row "$ok_node" "Node.js" "$(detail "$ok_node" "$node_v")"
    check_row "$ok_ag" "Antigravity" "$(detail "$ok_ag" "$ag_v")"
    check_row "$ok_code" "Claude in editor" "$(detail "$ok_code" "$code_v")"
    check_row "$ok_rtl" "Hebrew support" "$(detail "$ok_rtl" "$rtl_v")"
    check_row "$ok_claude" "Claude command" "$(detail "$ok_claude" "$claude_v")"
    rule_line

    if [ "$ok_git" = 1 ] && [ "$ok_node" = 1 ] && [ "$ok_ag" = 1 ] && [ "$ok_code" = 1 ] && [ "$ok_rtl" = 1 ] && [ "$ok_claude" = 1 ]; then
        printf '\n  %sYou are all set. Everything is installed and ready to go.%s\n\n' "$C_GREEN" "$C_RESET"
    else
        echo
        if [ "$OS" = linux ] && [ "$ok_ag" = 0 ]; then
            note "Almost there. On Linux, install the Antigravity editor yourself:"
            note "  https://antigravity.google/download/linux"
            note "Then run this command again to add the Claude extensions."
        else
            note "Almost there. A few things did not finish installing."
            note "Please run this command again. If it keeps happening, restart and retry."
            if { [ "$ok_code" = 0 ] || [ "$ok_rtl" = 0 ]; } && [ "$ok_ag" = 1 ]; then
                note "If Antigravity is new, open it once (sign in with Google), then run this again."
            fi
        fi
        echo
    fi
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
main() {
    detect_os
    [ "$OS" = linux ] && detect_linux_pkg

    banner
    $DRY_RUN && note "DRY RUN - nothing will be installed."

    ensure_sudo
    install_git || true
    install_node || true
    install_antigravity || true
    install_extensions || true
    install_claude_cli || true
    if [ -n "$SUDO_KEEPALIVE_PID" ]; then kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true; fi

    show_results
}

main
