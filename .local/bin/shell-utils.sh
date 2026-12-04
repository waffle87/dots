#!/usr/bin/env bash

# Installs prebuilt binaries into /usr/local/bin and records the installed
# release tag per tool, so `upgrade` knows what is out of date.
#
# Usage:
#   sudo ./shell-utils.sh install [-f] [tool ...]   install tools (default: all)
#   sudo ./shell-utils.sh upgrade [tool ...]        upgrade installed tools
#        ./shell-utils.sh status                    show installed vs. latest
#
# Environment overrides:
#   INSTALL_DIR  (default /usr/local/bin)
#   STATE_DIR    (default /var/lib/shell-utils)

set -uo pipefail

INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
STATE_DIR="${STATE_DIR:-/var/lib/shell-utils}"

TOOLS=(bat eza fd fzf ripgrep sd starship typst vivid uv zoxide nvim zellij)

# ---------------------------------------------------------------- helpers ---

if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_DIM=''; C_OFF=''
fi

info() { printf '%s\n' "$*"; }
ok()   { printf '%s%s%s\n' "$C_GRN" "$*" "$C_OFF"; }
warn() { printf '%s%s%s\n' "$C_YEL" "$*" "$C_OFF" >&2; }
err()  { printf '%s%s%s\n' "$C_RED" "$*" "$C_OFF" >&2; }
die()  { err "error: $*"; exit 1; }

case "$(uname -m)" in
  x86_64|amd64)  ARCH=x86_64;  GOARCH=amd64; XARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64; GOARCH=arm64; XARCH=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

# spec <tool>: sets REPO, ASSET (filename template), BINS (binaries to install)
# and, for tools that ship more than a single binary, TREE (see below).
# ASSET may be .tar.gz or .tar.xz (anything GNU tar can unpack).
# Template tokens: {tag} release tag as published (e.g. v1.2.3)
#                  {ver} tag without a leading "v"
#                  {arch} x86_64 / aarch64     
#                  {goarch} amd64 / arm64
#                  {xarch} x86_64 / arm64
# TREE: if set, the whole extracted archive is installed to that directory and
#       each BINS entry is symlinked from $INSTALL_DIR to $TREE/bin/<name>.
spec() {
  TREE=''
  case "$1" in
    bat)      REPO=sharkdp/bat;           ASSET='bat-{tag}-{arch}-unknown-linux-gnu.tar.gz';      BINS=(bat) ;;
    eza)      REPO=eza-community/eza;     ASSET='eza_{arch}-unknown-linux-gnu.tar.gz';            BINS=(eza) ;;
    fd)       REPO=sharkdp/fd;            ASSET='fd-{tag}-{arch}-unknown-linux-gnu.tar.gz';       BINS=(fd) ;;
    fzf)      REPO=junegunn/fzf;          ASSET='fzf-{ver}-linux_{goarch}.tar.gz';                BINS=(fzf) ;;
    ripgrep)  REPO=burntsushi/ripgrep;    ASSET='ripgrep-{ver}-{arch}-unknown-linux-musl.tar.gz'; BINS=(rg) ;;
    sd)       REPO=chmln/sd;              ASSET='sd-{tag}-{arch}-unknown-linux-musl.tar.gz';      BINS=(sd) ;;
    starship) REPO=starship/starship;     ASSET='starship-{arch}-unknown-linux-musl.tar.gz';      BINS=(starship) ;;
    typst)    REPO=typst/typst;           ASSET='typst-{arch}-unknown-linux-musl.tar.xz';         BINS=(typst) ;;
    vivid)    REPO=sharkdp/vivid;         ASSET='vivid-{tag}-{arch}-unknown-linux-gnu.tar.gz';    BINS=(vivid) ;;
    uv)       REPO=astral-sh/uv;          ASSET='uv-{arch}-unknown-linux-gnu.tar.gz';             BINS=(uv uvx) ;;
    zoxide)   REPO=ajeetdsouza/zoxide;    ASSET='zoxide-{ver}-{arch}-unknown-linux-musl.tar.gz';  BINS=(zoxide) ;;
    nvim)     REPO=neovim/neovim;         ASSET='nvim-linux-{xarch}.tar.gz';                      BINS=(nvim); TREE=/opt/nvim ;;
    zellij)   REPO=zellij-org/zellij;     ASSET='zellij-no-web-x86_64-unknown-linux-musl.tar.gz'; BINS=(zellij) ;;
    *) return 1 ;;
  esac
}

# Latest release tag, taken from the /releases/latest redirect. Helps avoid the
# GitHub API and its 60 requests/hour unauthenticated rate limit.
latest_tag() {
  local url
  url=$(curl -fsSIL -o /dev/null -w '%{url_effective}' \
        "https://github.com/$1/releases/latest") || return 1
  url=${url%/}
  [[ $url == */releases/tag/* ]] || return 1
  printf '%s\n' "${url##*/}"
}

installed_version() {
  local f="$STATE_DIR/$1"
  [[ -r $f ]] && cat "$f" || true
}

asset_url() {
  local tag=$1 name=$ASSET ver
  ver=${tag#v}
  name=${name//\{tag\}/$tag}
  name=${name//\{ver\}/$ver}
  name=${name//\{arch\}/$ARCH}
  name=${name//\{goarch\}/$GOARCH}
  name=${name//\{xarch\}/$XARCH}
  printf 'https://github.com/%s/releases/download/%s/%s\n' "$REPO" "$tag" "$name"
}

require_root() {
  [[ $EUID -eq 0 ]] || die "this command must be run as root (try: sudo $0 $*)"
}

ensure_deps() {
  local missing=() c
  for c in curl tar xz find install; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0

  if command -v apt-get >/dev/null 2>&1; then
    info "Installing prerequisites via apt: curl tar xz-utils findutils coreutils ca-certificates"
    apt-get update -qq && apt-get install -y -qq curl tar xz-utils findutils coreutils ca-certificates \
      || die "failed to install prerequisites"
  else
    die "missing required commands: ${missing[*]}"
  fi
}

_fetch_and_install() {
  local url=$1 tmp=$2 b src top
  mkdir -p "$tmp/x"
  curl -fsSL "$url" -o "$tmp/asset" || { err "  download failed: $url"; return 1; }
  tar -xf "$tmp/asset" -C "$tmp/x" || { err "  extract failed"; return 1; }

  if [[ -n $TREE ]]; then
    # Tree install (e.g. Neovim needs its runtime files next to the binary).
    top=$(find "$tmp/x" -mindepth 1 -maxdepth 1 -type d -print -quit)
    [[ -n $top ]] || { err "  unexpected archive layout"; return 1; }
    rm -rf "$TREE.new" "$TREE.old"
    mv "$top" "$TREE.new"                      || { err "  failed to stage $TREE"; return 1; }
    [[ -e $TREE ]] && mv "$TREE" "$TREE.old"
    mv "$TREE.new" "$TREE"                     || { err "  failed to install $TREE"; return 1; }
    rm -rf "$TREE.old"
    for b in "${BINS[@]}"; do
      [[ -x $TREE/bin/$b ]] || { err "  binary '$b' not found in $TREE/bin"; return 1; }
      ln -sfn "$TREE/bin/$b" "$INSTALL_DIR/$b"  || { err "  failed to link $b"; return 1; }
    done
    return 0
  fi

  for b in "${BINS[@]}"; do
    src=$(find "$tmp/x" -type f -name "$b" -print -quit)
    [[ -n $src ]] || { err "  binary '$b' not found in archive"; return 1; }
    install -m 0755 "$src" "$INSTALL_DIR/$b" || { err "  failed to install $b"; return 1; }
  done
}

# install_tool <tool> <force:0|1>
# Installs the latest release unless that exact tag is already installed.
install_tool() {
  local name=$1 force=${2:-0} tag cur url tmp
  spec "$name" || { err "unknown tool: $name"; return 1; }

  tag=$(latest_tag "$REPO") || { err "$name: could not determine latest release"; return 1; }
  cur=$(installed_version "$name")

  if [[ $cur == "$tag" && $force -eq 0 ]]; then
    info "$name: already at $tag"
    return 0
  fi

  url=$(asset_url "$tag")
  if [[ -n $cur ]]; then
    info "$name: $cur -> $tag"
  else
    info "$name: installing $tag"
  fi

  tmp=$(mktemp -d) || return 1
  if ! _fetch_and_install "$url" "$tmp"; then
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"

  mkdir -p "$STATE_DIR" && printf '%s\n' "$tag" > "$STATE_DIR/$name" \
    || { err "$name: installed, but failed to record version in $STATE_DIR"; return 1; }
  ok "$name: done"
}

# ----------------------------------------------------------------- commands ---

select_tools() {
  SELECTED=()
  if [[ $# -eq 0 ]]; then
    SELECTED=("${TOOLS[@]}")
    return 0
  fi
  local t
  for t in "$@"; do
    spec "$t" || die "unknown tool: $t (known: ${TOOLS[*]})"
    SELECTED+=("$t")
  done
}

cmd_install() {
  local force=0
  if [[ ${1:-} == -f || ${1:-} == --force ]]; then force=1; shift; fi
  require_root "install"
  ensure_deps
  select_tools "$@"
  mkdir -p "$INSTALL_DIR" "$STATE_DIR"

  local t failed=()
  for t in "${SELECTED[@]}"; do
    install_tool "$t" "$force" || failed+=("$t")
  done
  report_failures "${failed[@]}"
}

cmd_upgrade() {
  require_root "upgrade"
  ensure_deps
  select_tools "$@"

  local t failed=() skipped=0
  for t in "${SELECTED[@]}"; do
    if [[ -z $(installed_version "$t") ]]; then
      info "$t: not installed via this script (use 'install'), skipping"
      skipped=1
      continue
    fi
    install_tool "$t" 0 || failed+=("$t")
  done
  report_failures "${failed[@]}"
}

cmd_status() {
  ensure_deps
  select_tools "$@"
  local t cur tag state
  printf '%-10s %-14s %-14s %s\n' TOOL INSTALLED LATEST STATUS
  for t in "${SELECTED[@]}"; do
    spec "$t"
    cur=$(installed_version "$t")
    tag=$(latest_tag "$REPO") || tag='?'
    if   [[ -z $cur ]];        then state="${C_DIM}not installed${C_OFF}"
    elif [[ $tag == '?' ]];    then state="${C_YEL}unknown${C_OFF}"
    elif [[ $cur == "$tag" ]]; then state="${C_GRN}up to date${C_OFF}"
    else                            state="${C_YEL}update available${C_OFF}"
    fi
    printf '%-10s %-14s %-14s %s\n' "$t" "${cur:--}" "$tag" "$state"
  done
}

report_failures() {
  if [[ $# -gt 0 ]]; then
    err "failed: $*"
    exit 1
  fi
}

usage() {
  sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'
  info "Known tools: ${TOOLS[*]}"
}

# --------------------------------------------------------------------- main ---

main() {
  local cmd=${1:-help}
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    install)           cmd_install "$@" ;;
    upgrade|update)    cmd_upgrade "$@" ;;
    status|list)       cmd_status  "$@" ;;
    help|-h|--help)    usage ;;
    *) err "unknown command: $cmd"; usage; exit 1 ;;
  esac
}

main "$@"
