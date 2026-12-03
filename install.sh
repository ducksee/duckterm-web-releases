#!/usr/bin/env sh
# DuckTerm Web transactional installer for macOS, Linux, and WSL.
# Windows uses install-web.ps1. A network install requires the published
# SHA256SUMS entry; a local/offline install can pin DUCKTERM_SHA256.
set -eu

REPO="ducksee/duckterm-web-releases"
APP_DIR="${DUCKTERM_APP_DIR:-$HOME/.duckterm/app}"
MIN_NODE_MAJOR=22
MIN_NODE_MINOR=5

say()  { printf '\033[1;36m[duckterm]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[duckterm]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[duckterm]\033[0m %s\n' "$*" >&2; exit 1; }

valid_version() { printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; }
valid_port() {
  case "$1" in
    ""|0*|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 5 ] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

case "$APP_DIR" in
  ""|/|"$HOME") die "refusing unsafe DUCKTERM_APP_DIR: ${APP_DIR:-<empty>}" ;;
esac
if [ -e "$APP_DIR/.git" ]; then
  die "refusing to overwrite git repository at DUCKTERM_APP_DIR: $APP_DIR"
fi
if [ -n "${DUCKTERM_PORT:-}" ] && ! valid_port "$DUCKTERM_PORT"; then
  die "invalid DUCKTERM_PORT: $DUCKTERM_PORT (expected integer 1-65535)"
fi

resolve_latest_version() {
  candidate=$(curl -fsSL --connect-timeout 10 --max-time 20 \
    "https://raw.githubusercontent.com/$REPO/main/LATEST" 2>/dev/null | tr -d '\r\n') \
    || candidate=""
  if [ -n "$candidate" ] && valid_version "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
  effective=$(curl -fsSL --connect-timeout 10 --max-time 20 -o /dev/null \
    -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null) \
    || effective=""
  candidate=${effective##*/}; candidate=${candidate#v}
  if [ -n "$candidate" ] && valid_version "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
  candidate=$(curl -fsSL --connect-timeout 10 --max-time 20 \
    "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
    | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/') \
    || candidate=""
  if [ -n "$candidate" ] && valid_version "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
  return 1
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

node_supported() {
  cand=$1
  [ -n "$cand" ] && [ -x "$cand" ] || return 1
  v=$("$cand" -p 'process.versions.node' 2>/dev/null) || return 1
  maj=$(printf '%s' "$v" | cut -d. -f1)
  min=$(printf '%s' "$v" | cut -d. -f2)
  [ "${maj:-0}" -gt "$MIN_NODE_MAJOR" ] 2>/dev/null || {
    [ "${maj:-0}" -eq "$MIN_NODE_MAJOR" ] 2>/dev/null &&
      [ "${min:-0}" -ge "$MIN_NODE_MINOR" ] 2>/dev/null
  }
}

shell_quote() {
  # POSIX single-quote serialization for the generated launcher/profile.
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

path_contains_dir() {
  case ":${PATH:-}:" in
    *:"$1":*) return 0 ;;
    *) return 1 ;;
  esac
}

find_node() {
  for cand in \
    "$(command -v node 2>/dev/null || true)" \
    /opt/homebrew/bin/node /usr/local/bin/node /usr/bin/node \
    "$HOME"/.nvm/versions/node/*/bin/node
  do
    if node_supported "$cand"; then
      printf '%s\n' "$cand"; return 0
    fi
  done
  return 0
}

case "$(uname -s)" in
  Darwin) OS=darwin ;;
  Linux) OS=linux ;;
  *) die "unsupported OS: $(uname -s); use install-web.ps1 on Windows" ;;
esac
case "$(uname -m)" in
  arm64|aarch64) ARCH=arm64 ;;
  x86_64|amd64) ARCH=x64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

# A Homebrew formula is a package *and* a supervisor identity. Installing the
# generic app-owned LaunchAgent beside it would create two KeepAlive owners for
# the same port. Match Hookd's proven policy: fail before downloading or
# replacing any bytes, and direct authorized canaries to the dedicated
# Homebrew convergence script. A no-service extraction is harmless, while an
# explicit migration remains available for an operator who deliberately wants
# to leave Homebrew ownership.
homebrew_bin=""
homebrew_formula_installed=0
homebrew_was_running=0
if [ "$OS" = darwin ]; then
  for brew in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [ -x "$brew" ] || continue
    if "$brew" list --versions duckterm-web >/dev/null 2>&1; then
      homebrew_bin="$brew"
      homebrew_formula_installed=1
      break
    fi
  done
  if [ "$homebrew_formula_installed" -eq 1 ] &&
    [ "${DUCKTERM_NO_SERVICE:-}" != 1 ] &&
    [ "${DUCKTERM_MIGRATE_HOMEBREW:-}" != 1 ]; then
    die "Homebrew duckterm-web is installed; use converge-macos-homebrew-web-dev.sh for a private canary, or brew upgrade for a published build"
  fi
fi

SYS_NODE=$(find_node)
FLAVOR=${DUCKTERM_FLAVOR:-}
if [ -z "$FLAVOR" ]; then [ -n "$SYS_NODE" ] && FLAVOR=tiny || FLAVOR=full; fi
case "$FLAVOR" in tiny) ASSET_SUFFIX=tiny ;; full) ASSET_SUFFIX="full-$OS-$ARCH" ;; *) die "DUCKTERM_FLAVOR must be tiny or full" ;; esac
say "platform: $OS-$ARCH | node: ${SYS_NODE:-bundled} | flavor: $FLAVOR"

download_tmp=""
stage=""
backup="${APP_DIR}.rollback.$$"
had_previous_app=0
activation_started=0
activated=0
install_committed=0
rollback_done=0
service_stopped=0
install_lock_file="$HOME/.duckterm/web-install.lock"
install_lock_tmp=""
install_lock_owner=""
install_lock_held=0

release_install_lock() {
  if [ -n "$install_lock_tmp" ]; then
    rm -f "$install_lock_tmp" 2>/dev/null || true
    install_lock_tmp=""
  fi
  if [ "$install_lock_held" -eq 1 ]; then
    _cur_owner=$(cat "$install_lock_file" 2>/dev/null || true)
    if [ "$_cur_owner" = "$install_lock_owner" ]; then
      rm -f "$install_lock_file" 2>/dev/null || true
    fi
    install_lock_held=0
  fi
}

cleanup() {
  _exit_status=$?
  trap '' EXIT HUP INT TERM
  set +e
  _needs_rollback=0
  if [ "$install_committed" -eq 0 ]; then
    if [ "$activated" -eq 1 ] || [ -d "$backup" ] || { [ "$activation_started" -eq 1 ] && [ "$had_previous_app" -eq 0 ] && [ -e "$APP_DIR" ]; }; then
      _needs_rollback=1
    fi
  fi
  if [ "$_needs_rollback" -eq 1 ] && [ "$rollback_done" -eq 0 ]; then
    if type rollback_restore >/dev/null 2>&1; then
      rollback_restore || true
    fi
  elif [ "$install_committed" -eq 0 ] && [ "$rollback_done" -eq 0 ]; then
    if type restart_previous_service >/dev/null 2>&1; then
      if [ "$service_stopped" -eq 1 ]; then restart_previous_service || warn "ROLLBACK INCOMPLETE: previous service did not restart"; fi
    fi
  fi
  [ -z "$download_tmp" ] || rm -rf "$download_tmp"
  [ -z "$stage" ] || rm -rf "$stage"
  release_install_lock
  exit "$_exit_status"
}
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT

app_parent=$(dirname "$APP_DIR")
mkdir -p "$app_parent"
mkdir -p "$HOME/.duckterm"
chmod 0700 "$HOME/.duckterm" 2>/dev/null || true

acquire_install_lock() {
  # Atomic single-file owner lock via link(2): the owner string (pid:stamp) is
  # fully written to a private temp file BEFORE `ln` publishes it at
  # `$install_lock_file`, so no concurrent process can ever observe an empty
  # lock file. Stale-owner reaping is serialized per dead owner via an atomic
  # `mkdir` reap guard so two concurrent reapers can never delete a newly
  # acquired lock.
  install_lock_owner="$$:$(date +%s 2>/dev/null || echo 0)"
  install_lock_tmp="$HOME/.duckterm/.web-install.lock.$$"
  rm -f "$install_lock_tmp" 2>/dev/null || true
  printf '%s\n' "$install_lock_owner" >"$install_lock_tmp"
  if ln "$install_lock_tmp" "$install_lock_file" 2>/dev/null; then
    rm -f "$install_lock_tmp" 2>/dev/null || true
    install_lock_tmp=""
    install_lock_held=1
    return 0
  fi
  _existing_owner=$(cat "$install_lock_file" 2>/dev/null || true)
  _existing_pid=$(printf '%s' "$_existing_owner" | cut -d: -f1 | tr -cd '0-9')
  if [ -z "$_existing_owner" ] || [ -z "$_existing_pid" ]; then
    die "another DuckTerm Web install is already in progress (unreadable lock: $install_lock_file)"
  fi
  if kill -0 "$_existing_pid" 2>/dev/null; then
    die "another DuckTerm Web install is already in progress (pid $_existing_pid)"
  fi
  _reap_token=$(printf '%s' "$_existing_owner" | tr -cd '0-9A-Za-z._-')
  _reap_dir="$HOME/.duckterm/.web-install.reap.${_reap_token:-stale}"
  if mkdir "$_reap_dir" 2>/dev/null; then
    _recheck=$(cat "$install_lock_file" 2>/dev/null || true)
    if [ "$_recheck" = "$_existing_owner" ]; then
      rm -f "$install_lock_file" 2>/dev/null || true
    fi
    rmdir "$_reap_dir" 2>/dev/null || true
    if ln "$install_lock_tmp" "$install_lock_file" 2>/dev/null; then
      rm -f "$install_lock_tmp" 2>/dev/null || true
      install_lock_tmp=""
      install_lock_held=1
      return 0
    fi
  fi
  die "another DuckTerm Web install is already in progress (lock busy: $install_lock_file)"
}
acquire_install_lock

download_tmp=$(mktemp -d)
stage=$(mktemp -d "${APP_DIR}.stage.XXXXXX")

probe_base_url_for_bind() {
  _host=$(printf '%s' "${1:-127.0.0.1}" | tr '[:upper:]' '[:lower:]')
  _port="${2:-1420}"
  case "$_host" in
    127.0.0.1|"") printf 'http://127.0.0.1:%s' "$_port" ;;
    localhost) printf 'http://localhost:%s' "$_port" ;;
    ::1|"[::1]") printf 'http://[::1]:%s' "$_port" ;;
    0.0.0.0) printf 'https://127.0.0.1:%s' "$_port" ;;
    ::|"[::]") printf 'https://localhost:%s' "$_port" ;;
    \[*\]) printf 'https://%s:%s' "$_host" "$_port" ;;
    *:*) printf 'https://[%s]:%s' "$_host" "$_port" ;;
    *) printf 'https://%s:%s' "$_host" "$_port" ;;
  esac
}

probe_expected_runtime() {
  _base="$1"
  _want_ver="$2"
  _node_bin="$3"
  _want_build="${4:-}"
  _min_started_ms="${5:-0}"
  _rt_json=$(curl -q -g --noproxy '*' -kfsS --max-time 2 "$_base/api/runtime-version" 2>/dev/null) || return 1
  "$_node_bin" -e '
const want = process.argv[1];
const raw = process.argv[2];
const wantBuild = process.argv[3] || "";
const minStarted = Number(process.argv[4] || 0);
try {
  const d = JSON.parse(raw);
  if (!d || d.version !== want || d.dist_ready !== true || d.restart_required === true) process.exit(1);
  if (wantBuild && d.bridge_build !== wantBuild) process.exit(1);
  if (minStarted > 0 && !(typeof d.bridge_started_at === "number" && d.bridge_started_at >= minStarted)) process.exit(1);
  process.exit(0);
} catch {}
process.exit(1);
' "$_want_ver" "$_rt_json" "$_want_build" "$_min_started_ms" || return 1
  _root_html=$(curl -q -g --noproxy '*' -kfsS --max-time 2 "$_base/" 2>/dev/null) || return 1
  printf '%s' "$_root_html" | grep -Eq '<title>[^<]*DuckTerm|__DUCKTERM_BRIDGE_PORT__|terminal-mount|duckterm-mark'
}

# Verify directly against the OS kernel TCP tables that the live accepting peer
# on ($_base, $_port) AND every same-family LISTEN socket belong to the
# registered service owner PID set (or foreground app owner PID set).
# - Uses a direct zero-proxy TCP connect + kernel ESTABLISHED 4-tuple lookup so
#   an unrelated `ipv6Only: true` `[::]` listener never false-fails an IPv4
#   owner while a foreign dual-stack `[::]` listener IS caught and rejected.
# - When expected runtime identity ($_want_ver) is supplied, fetches
#   /api/runtime-version and / SPA directly over the OS-kernel-verified socket
#   (wrapped in TLS for https://), eliminating proxy/split-brain spoofing.
# - Retries transient Linux accept-queue states (inode === 0 / pre-fd_install)
#   within a bounded window while failing closed on /proc read errors, foreign
#   PIDs, post-connect resets, or deadline expiry.
# - Never reads or transmits any owner auth token to an unverified socket.
probe_service_owner() {
  _base="$1"
  _port="$2"
  _node_bin="$3"
  _app_dir="$4"
  _owner_mode="$5"
  _owner_pids="$6"
  _want_ver="${7:-}"
  _want_build="${8:-}"
  _min_started_ms="${9:-0}"
  "$_node_bin" -e '
const fs = require("fs");
const http = require("http");
const net = require("net");
const os = require("os");
const path = require("path");
const tls = require("tls");
const { execFileSync } = require("child_process");
const baseUrl = process.argv[1] || "";
const port = Number(process.argv[2]);
const appDir = process.argv[3] || "";
const mode = process.argv[4] || "managed";
const ownerPids = new Set(String(process.argv[5] || "").split(/[\s,]+/).map((s) => Number(s)).filter((n) => Number.isInteger(n) && n > 0));
const wantVer = process.argv[6] || "";
const wantBuild = process.argv[7] || "";
const minStarted = Number(process.argv[8] || 0);
if (!Number.isInteger(port) || port <= 0 || ownerPids.size === 0) process.exit(1);

let probeHost = "127.0.0.1";
let isHttps = false;
try {
  const parsed = new URL(baseUrl);
  probeHost = parsed.hostname.replace(/^\[|\]$/g, "").toLowerCase() || "127.0.0.1";
  isHttps = parsed.protocol === "https:";
} catch {
  probeHost = String(baseUrl || "127.0.0.1").replace(/^\[|\]$/g, "").toLowerCase();
  isHttps = /^https:/i.test(String(baseUrl || ""));
}

function isIpv4(h) {
  return /^(?:\d{1,3}\.){3}\d{1,3}$/.test(h);
}

function normalizeIpv6(raw) {
  const s = String(raw || "").trim().replace(/^\[|\]$/g, "").toLowerCase().split("%")[0];
  if (!s.includes(":")) return null;
  let work = s;
  const v4Tail = /:(\d{1,3}(?:\.\d{1,3}){3})$/.exec(work);
  if (v4Tail) {
    const oct = v4Tail[1].split(".").map((n) => Number(n));
    if (oct.some((n) => n < 0 || n > 255)) return null;
    work = work.slice(0, v4Tail.index + 1)
      + ((oct[0] << 8) | oct[1]).toString(16) + ":"
      + ((oct[2] << 8) | oct[3]).toString(16);
  }
  const halves = work.split("::");
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(":") : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  const missing = halves.length === 2 ? 8 - (left.length + right.length) : 0;
  if (missing < 0 || (halves.length === 1 && left.length !== 8)) return null;
  const full = [...left, ...Array(missing).fill("0"), ...right];
  if (full.length !== 8 || full.some((g) => !/^[0-9a-f]{1,4}$/.test(g))) return null;
  return full.map((g) => g.padStart(4, "0")).join(":");
}

const V6_ZERO = "0000:0000:0000:0000:0000:0000:0000:0000";
const V6_LOOPBACK = "0000:0000:0000:0000:0000:0000:0000:0001";

function unwrapMappedIpv4(norm6) {
  if (!norm6 || !norm6.startsWith("0000:0000:0000:0000:0000:ffff:")) return null;
  const hi = parseInt(norm6.slice(30, 34), 16);
  const lo = parseInt(norm6.slice(35, 39), 16);
  return `${(hi >> 8) & 255}.${hi & 255}.${(lo >> 8) & 255}.${lo & 255}`;
}

function canonicalIp(raw) {
  const s = String(raw || "").trim().replace(/^\[|\]$/g, "").toLowerCase().split("%")[0];
  if (!s) return "";
  if (isIpv4(s)) return s;
  const norm6 = s.includes(":") ? normalizeIpv6(s) : null;
  if (!norm6) return "";
  return unwrapMappedIpv4(norm6) || norm6;
}

// Same-family LISTEN matcher: IPv4 targets match IPv4 exact + 0.0.0.0 ONLY
// (never falsely conflating an ipv6Only=true `::` listener with IPv4; actual
// dual-stack acceptance is proven via the live ESTABLISHED 4-tuple below).
function listenSocketMatchesFamily(localAddr, family, targetHost) {
  const raw = String(localAddr || "").trim().replace(/^\[|\]$/g, "").toLowerCase().split("%")[0];
  const fam = String(family || "").toUpperCase();
  const norm6 = raw.includes(":") ? normalizeIpv6(raw) : null;
  const mapped4 = unwrapMappedIpv4(norm6);
  const addr4 = isIpv4(raw) ? raw : mapped4;
  const isV4Wildcard = addr4 === "0.0.0.0" || (raw === "*" && fam !== "IPV6");
  const isV6Wildcard = norm6 === V6_ZERO || (raw === "*" && fam === "IPV6");
  if (targetHost === "localhost") {
    return isV4Wildcard || isV6Wildcard || addr4 === "127.0.0.1" || norm6 === V6_LOOPBACK;
  }
  const target6Raw = targetHost.includes(":") ? normalizeIpv6(targetHost) : null;
  const target4 = isIpv4(targetHost) ? targetHost : unwrapMappedIpv4(target6Raw);
  const target6 = target4 ? null : target6Raw;
  if (target4) {
    return isV4Wildcard || addr4 === target4;
  }
  if (target6) {
    return isV6Wildcard || norm6 === target6;
  }
  return true;
}

function decodeProcIpv4(hexIp) {
  if (!/^[0-9a-fA-F]{8}$/.test(hexIp)) return "";
  const bytes = [0, 2, 4, 6].map((i) => parseInt(hexIp.slice(i, i + 2), 16));
  if (os.endianness() === "LE") bytes.reverse();
  return bytes.join(".");
}

function decodeProcIpv6(hexIp) {
  if (!/^[0-9a-fA-F]{32}$/.test(hexIp)) return "";
  const le = os.endianness() === "LE";
  const groups = [];
  for (let w = 0; w < 4; w += 1) {
    const word = hexIp.slice(w * 8, w * 8 + 8);
    const bytes = [0, 2, 4, 6].map((i) => parseInt(word.slice(i, i + 2), 16));
    if (le) bytes.reverse();
    groups.push(((bytes[0] << 8) | bytes[1]).toString(16).padStart(4, "0"));
    groups.push(((bytes[2] << 8) | bytes[3]).toString(16).padStart(4, "0"));
  }
  return groups.join(":");
}

function getParentPid(pid) {
  if (process.platform === "linux") {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8");
      const rparen = stat.lastIndexOf(")");
      if (rparen < 0) return 0;
      const fields = stat.slice(rparen + 2).trim().split(/\s+/);
      const ppid = Number(fields[1]);
      return Number.isInteger(ppid) && ppid > 0 ? ppid : 0;
    } catch { return 0; }
  }
  try {
    const out = execFileSync("/bin/ps", ["-o", "ppid=", "-p", String(pid)], { encoding: "utf8", timeout: 2000 }).trim();
    const ppid = Number(out);
    return Number.isInteger(ppid) && ppid > 0 ? ppid : 0;
  } catch { return 0; }
}

function ownedBySet(pid) {
  let cur = pid;
  for (let hops = 0; hops < 4 && cur > 0; hops += 1) {
    if (ownerPids.has(cur)) return true;
    if (cur <= 1) return false;
    cur = getParentPid(cur);
  }
  return false;
}

function linuxPidMatchesAppDir(pid) {
  if (!appDir) return true;
  let realApp = appDir;
  try { realApp = fs.realpathSync(appDir); } catch {}
  try {
    const cmd = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8").replace(/\0/g, " ");
    if (cmd.includes(appDir) || cmd.includes(realApp)) return true;
  } catch {}
  try {
    const cwd = fs.readlinkSync(`/proc/${pid}/cwd`);
    if (cwd === appDir || cwd === realApp || cwd.startsWith(realApp + path.sep)) return true;
  } catch {}
  return false;
}

function isOwnedPid(pid) {
  if (!ownedBySet(pid)) return false;
  if (process.platform === "linux" && mode === "managed" && !linuxPidMatchesAppDir(pid)) return false;
  return true;
}

function mapLinuxInodesToPids(inodes) {
  const inodeOwners = new Map();
  if (inodes.size === 0) return inodeOwners;
  let entries = [];
  try { entries = fs.readdirSync("/proc"); } catch { return null; }
  for (const name of entries) {
    if (!/^[1-9][0-9]*$/.test(name)) continue;
    let fds = [];
    try { fds = fs.readdirSync(`/proc/${name}/fd`); } catch { continue; }
    for (const fd of fds) {
      let link = "";
      try { link = fs.readlinkSync(`/proc/${name}/fd/${fd}`); } catch { continue; }
      if (inodes.has(link)) {
        if (!inodeOwners.has(link)) inodeOwners.set(link, new Set());
        inodeOwners.get(link).add(Number(name));
      }
    }
  }
  return inodeOwners;
}

function readLinuxTcpTables(targetHost) {
  const rows = [];
  const targetIsV6 = Boolean(normalizeIpv6(targetHost));
  for (const [file, family] of [["/proc/net/tcp", "IPv4"], ["/proc/net/tcp6", "IPv6"]]) {
    let text = "";
    try {
      text = fs.readFileSync(file, "utf8");
    } catch (err) {
      // Only treat missing /proc/net/tcp6 (IPv6 disabled in kernel) as empty
      // when not probing an IPv6 target. EACCES/EIO/etc. MUST fail closed.
      if (err && err.code === "ENOENT" && family === "IPv6" && !targetIsV6) continue;
      return null;
    }
    for (const line of text.split(/\r?\n/).slice(1)) {
      const cols = line.trim().split(/\s+/);
      if (cols.length < 10) continue;
      const [lHexIp, lHexPort] = cols[1].split(":");
      const [rHexIp, rHexPort] = cols[2].split(":");
      const localAddr = family === "IPv4" ? decodeProcIpv4(lHexIp || "") : decodeProcIpv6(lHexIp || "");
      const remAddr = family === "IPv4" ? decodeProcIpv4(rHexIp || "") : decodeProcIpv6(rHexIp || "");
      rows.push({
        family,
        state: cols[3],
        localAddr,
        localPort: parseInt(lHexPort || "", 16),
        remAddr,
        remPort: parseInt(rHexPort || "", 16),
        inode: cols[9],
      });
    }
  }
  return rows;
}

function verifyLinuxSameFamilyListen(targetPort, targetHost) {
  const rows = readLinuxTcpTables(targetHost);
  if (!rows) return false;
  const relevantInodes = new Set();
  for (const r of rows) {
    if (r.state !== "0A" || r.localPort !== targetPort) continue;
    if (!r.localAddr || !listenSocketMatchesFamily(r.localAddr, r.family, targetHost)) continue;
    if (!r.inode || r.inode === "0") return false;
    relevantInodes.add(`socket:[${r.inode}]`);
  }
  if (relevantInodes.size === 0) return true;
  const inodeOwners = mapLinuxInodesToPids(relevantInodes);
  if (!inodeOwners) return false;
  for (const inode of relevantInodes) {
    const pids = inodeOwners.get(inode);
    if (!pids || pids.size === 0) return false;
    for (const pid of pids) {
      if (!isOwnedPid(pid)) return false;
    }
  }
  return true;
}

function findLinuxEstablishedServerPids(targetPort, clientPort, serverAddr, clientAddr, targetHost) {
  const rows = readLinuxTcpTables(targetHost);
  if (!rows) return null;
  const wantServer = canonicalIp(serverAddr);
  const wantClient = canonicalIp(clientAddr);
  const inodes = new Set();
  let sawUnassignedInode = false;
  for (const r of rows) {
    if (r.state !== "01" || r.localPort !== targetPort || r.remPort !== clientPort) continue;
    if (wantServer && canonicalIp(r.localAddr) !== wantServer) continue;
    if (wantClient && canonicalIp(r.remAddr) !== wantClient) continue;
    if (!r.inode || r.inode === "0") {
      // Passive socket still in kernel accept queue before accept4()/sock_graft().
      sawUnassignedInode = true;
      continue;
    }
    inodes.add(`socket:[${r.inode}]`);
  }
  if (inodes.size === 0) return [];
  const inodeOwners = mapLinuxInodesToPids(inodes);
  if (!inodeOwners) return null;
  const pids = new Set();
  let sawUnmappedInode = false;
  for (const inode of inodes) {
    const found = inodeOwners.get(inode);
    if (!found || found.size === 0) {
      // Transient window between sock_graft() and fd_install(), or foreign-UID EACCES:
      // retry within bounded window; still fails closed at deadline if unresolved.
      sawUnmappedInode = true;
      continue;
    }
    for (const pid of found) {
      if (pid !== process.pid) pids.add(pid);
    }
  }
  for (const pid of pids) {
    if (!isOwnedPid(pid)) return [...pids];
  }
  if (sawUnassignedInode || sawUnmappedInode) return [];
  return [...pids];
}

function verifyDarwinSameFamilyListen(targetPort, targetHost) {
  let out = "";
  try {
    out = execFileSync("/usr/sbin/lsof", ["-nP", `-iTCP:${targetPort}`, "-sTCP:LISTEN", "-Fptn"], { encoding: "utf8", timeout: 2500 });
  } catch {
    return false;
  }
  let curPid = 0;
  let curFam = "";
  for (const rawLine of out.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const tag = line[0];
    const val = line.slice(1);
    if (tag === "p") { curPid = Number(val) || 0; curFam = ""; }
    else if (tag === "f") { curFam = ""; }
    else if (tag === "t") { curFam = val; }
    else if (tag === "n" && curPid > 0) {
      const lastColon = val.lastIndexOf(":");
      if (lastColon <= 0) continue;
      if (Number(val.slice(lastColon + 1)) !== targetPort) continue;
      if (listenSocketMatchesFamily(val.slice(0, lastColon), curFam, targetHost)) {
        if (!isOwnedPid(curPid)) return false;
      }
    }
  }
  return true;
}

function findDarwinEstablishedServerPids(targetPort, clientPort, serverAddr, clientAddr) {
  let out = "";
  try {
    out = execFileSync("/usr/sbin/lsof", ["-nP", `-iTCP:${targetPort}`, "-sTCP:ESTABLISHED", "-Fptn"], { encoding: "utf8", timeout: 2500 });
  } catch {
    return [];
  }
  const wantServer = canonicalIp(serverAddr);
  const wantClient = canonicalIp(clientAddr);
  const pids = new Set();
  let curPid = 0;
  for (const rawLine of out.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) continue;
    const tag = line[0];
    const val = line.slice(1);
    if (tag === "p") { curPid = Number(val) || 0; }
    else if (tag === "n" && curPid > 0 && curPid !== process.pid) {
      const arrow = val.indexOf("->");
      if (arrow <= 0) continue;
      const left = val.slice(0, arrow);
      const right = val.slice(arrow + 2);
      const lColon = left.lastIndexOf(":");
      const rColon = right.lastIndexOf(":");
      if (lColon <= 0 || rColon <= 0) continue;
      if (Number(left.slice(lColon + 1)) !== targetPort || Number(right.slice(rColon + 1)) !== clientPort) continue;
      if (wantServer && canonicalIp(left.slice(0, lColon)) !== wantServer) continue;
      if (wantClient && canonicalIp(right.slice(0, rColon)) !== wantClient) continue;
      pids.add(curPid);
    }
  }
  return [...pids];
}

function verifyRuntimePayload(reqPath, body) {
  if (reqPath === "/api/runtime-version") {
    try {
      const d = JSON.parse(body);
      if (!d || d.version !== wantVer || d.dist_ready !== true || d.restart_required === true) return false;
      if (wantBuild && d.bridge_build !== wantBuild) return false;
      if (minStarted > 0 && !(typeof d.bridge_started_at === "number" && d.bridge_started_at >= minStarted)) return false;
      return true;
    } catch {
      return false;
    }
  }
  return /<title>[^<]*DuckTerm|__DUCKTERM_BRIDGE_PORT__|terminal-mount|duckterm-mark/.test(body);
}

function verifyConnectedEndpoint(connectHost, targetPort, reqPath) {
  return new Promise((resolve) => {
    let settled = false;
    let didConnect = false;
    let sock = null;
    let stream = null;
    let req = null;
    const finish = (val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { req?.destroy(); } catch {}
      try { if (stream && stream !== sock) stream.destroy(); } catch {}
      try { sock?.destroy(); } catch {}
      resolve(val);
    };
    const timer = setTimeout(() => finish({ connected: didConnect, ok: false }), reqPath ? 3500 : 1500);
    try {
      sock = net.connect({ host: connectHost, port: targetPort });
    } catch {
      return finish({ connected: false, ok: false });
    }
    sock.once("error", () => {
      finish({ connected: didConnect, ok: false });
    });
    sock.once("connect", () => {
      didConnect = true;
      const clientPort = sock.localPort;
      const clientAddr = sock.localAddress || "";
      const serverAddr = sock.remoteAddress || "";
      let attempts = 0;
      const check = () => {
        if (settled) return;
        const pids = process.platform === "linux"
          ? findLinuxEstablishedServerPids(targetPort, clientPort, serverAddr, clientAddr, connectHost)
          : findDarwinEstablishedServerPids(targetPort, clientPort, serverAddr, clientAddr);
        if (pids === null) {
          return finish({ connected: true, ok: false });
        }
        if (pids.length > 0) {
          if (!pids.every((p) => isOwnedPid(p))) {
            return finish({ connected: true, ok: false });
          }
          if (!reqPath) {
            return finish({ connected: true, ok: true });
          }
          try {
            stream = isHttps
              ? tls.connect({
                  socket: sock,
                  rejectUnauthorized: false,
                  ...(canonicalIp(connectHost) ? {} : { servername: connectHost }),
                })
              : sock;
            if (stream !== sock) {
              stream.once("error", () => finish({ connected: true, ok: false }));
            }
            const hostHdr = connectHost.includes(":") ? `[${connectHost}]:${targetPort}` : `${connectHost}:${targetPort}`;
            req = http.request({
              method: "GET",
              path: reqPath,
              headers: { Host: hostHdr, Connection: "close", "Accept-Encoding": "identity" },
              createConnection: () => stream,
            }, (res) => {
              if (res.statusCode !== 200) {
                res.resume();
                return finish({ connected: true, ok: false });
              }
              let body = "";
              let total = 0;
              res.setEncoding("utf8");
              res.on("data", (chunk) => {
                total += Buffer.byteLength(chunk, "utf8");
                if (total > 524288) {
                  finish({ connected: true, ok: false });
                  return;
                }
                body += chunk;
              });
              res.once("error", () => finish({ connected: true, ok: false }));
              res.once("end", () => finish({ connected: true, ok: verifyRuntimePayload(reqPath, body) }));
            });
            req.once("error", () => finish({ connected: true, ok: false }));
            req.end();
          } catch {
            finish({ connected: true, ok: false });
          }
          return;
        }
        attempts += 1;
        if (attempts >= 12) {
          return finish({ connected: true, ok: false });
        }
        setTimeout(check, 25);
      };
      check();
    });
  });
}

(async () => {
  const probeCanon = canonicalIp(probeHost);
  const listenHost = probeCanon === "0.0.0.0"
    ? "127.0.0.1"
    : probeCanon === V6_ZERO
      ? "localhost"
      : probeHost;
  const listenOk = process.platform === "linux"
    ? verifyLinuxSameFamilyListen(port, listenHost)
    : verifyDarwinSameFamilyListen(port, listenHost);
  if (!listenOk) process.exit(1);

  const targets = listenHost === "localhost" ? ["127.0.0.1", "::1"] : [listenHost];
  let anyConnected = false;
  for (const h of targets) {
    const res1 = await verifyConnectedEndpoint(h, port, wantVer ? "/api/runtime-version" : "");
    if (!res1.connected) continue;
    anyConnected = true;
    if (!res1.ok) process.exit(1);
    if (wantVer) {
      const res2 = await verifyConnectedEndpoint(h, port, "/");
      if (!res2.connected || !res2.ok) process.exit(1);
    }
  }
  process.exit(anyConnected ? 0 : 1);
})();
' "$_base" "$_port" "$_app_dir" "$_owner_mode" "$_owner_pids" "$_want_ver" "$_want_build" "$_min_started_ms"
}

VER=${DUCKTERM_VERSION:-}
if [ -n "${DUCKTERM_TARBALL:-}" ]; then
  [ -f "$DUCKTERM_TARBALL" ] || die "local tarball not found: $DUCKTERM_TARBALL"
  say "using local tarball $DUCKTERM_TARBALL"
  cp "$DUCKTERM_TARBALL" "$download_tmp/pkg.tar.gz"
  if [ -n "${DUCKTERM_SHA256:-}" ]; then
    got=$(sha256_file "$download_tmp/pkg.tar.gz")
    [ "$got" = "$DUCKTERM_SHA256" ] || die "sha256 mismatch (want $DUCKTERM_SHA256 got $got)"
    say "sha256 verified"
  fi
else
  [ -n "$VER" ] || VER=$(resolve_latest_version) \
    || die "could not resolve latest version (set DUCKTERM_VERSION or check network/proxy)"
  valid_version "$VER" || die "DUCKTERM_VERSION must be X.Y.Z (got '$VER')"
  ASSET="duckterm-web-v${VER}-${ASSET_SUFFIX}.tar.gz"
  release="https://github.com/$REPO/releases/download/v${VER}"
  say "downloading $ASSET"
  curl -fsSL -o "$download_tmp/SHA256SUMS" "$release/SHA256SUMS" \
    || die "release checksum manifest unavailable"
  want=$(grep " $ASSET\$" "$download_tmp/SHA256SUMS" | awk '{print $1}')
  [ -n "$want" ] || die "release checksum missing for $ASSET"
  curl -fsSL -o "$download_tmp/pkg.tar.gz" "$release/$ASSET" || die "download failed: $ASSET"
  got=$(sha256_file "$download_tmp/pkg.tar.gz")
  [ "$want" = "$got" ] || die "sha256 mismatch (want $want got $got)"
  say "sha256 verified"
fi

tar -xzf "$download_tmp/pkg.tar.gz" -C "$stage"
[ -f "$stage/package.json" ] || die "package is missing package.json"
[ -f "$stage/duckterm.mjs" ] || die "package is missing duckterm.mjs"
[ -f "$stage/service-manager.mjs" ] || die "package is missing service-manager.mjs"
if node_supported "$stage/node/node"; then STAGE_NODE="$stage/node/node"; else STAGE_NODE="$SYS_NODE"; fi
node_supported "$STAGE_NODE" || die "no compatible Node >=22.5 and package has no compatible bundled runtime"
package_version=$("$STAGE_NODE" -p "require(process.argv[1]).version" "$stage/package.json")
valid_version "$package_version" || die "package version is invalid: $package_version"
package_bridge_build=$("$STAGE_NODE" -e 'try { const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); if (typeof d.id === "string") process.stdout.write(d.id); } catch {}' "$stage/bridge-build-id.json" 2>/dev/null || true)
if [ -n "$VER" ] && [ "$package_version" != "$VER" ]; then die "package version $package_version does not match requested $VER"; fi
"$STAGE_NODE" "$stage/duckterm.mjs" version | grep -F "duckterm-web $package_version" >/dev/null \
  || die "staged launcher failed its version check"

# The service always uses absolute paths. Separately expose one stable CLI
# entry so a fresh interactive shell can run `duckterm-web` without knowing
# the versioned app directory or bundled Node location.
if [ -n "${DUCKTERM_CLI_BIN_DIR:-}" ]; then
  cli_bin_dir=$DUCKTERM_CLI_BIN_DIR
elif [ "$(id -u)" -eq 0 ]; then
  cli_bin_dir=/usr/local/bin
else
  cli_bin_dir="$HOME/.local/bin"
fi
case "$cli_bin_dir" in
  /*) ;;
  *) die "DUCKTERM_CLI_BIN_DIR must be absolute: $cli_bin_dir" ;;
esac
cli_path="$cli_bin_dir/duckterm-web"
cli_marker="# DuckTerm Web CLI wrapper"
cli_was_present=0
if [ -e "$cli_path" ] || [ -L "$cli_path" ]; then
  grep -Fq "$cli_marker" "$cli_path" 2>/dev/null ||
    die "refusing to replace an unmanaged CLI entry: $cli_path"
  cli_was_present=1
fi

cli_profile_path=""
cli_profile_kind=posix
cli_profile_was_present=0
if ! path_contains_dir "$cli_bin_dir"; then
  case "${SHELL##*/}" in
    zsh) cli_profile_path="$HOME/.zprofile" ;;
    fish)
      cli_profile_path="$HOME/.config/fish/conf.d/duckterm-web-path.fish"
      cli_profile_kind=fish
      ;;
    *) cli_profile_path="$HOME/.profile" ;;
  esac
fi

# Service registration and runtime config are part of the same transaction as
# the application directory. A previous installer restored only APP_DIR; if a
# new systemd unit was invalid, rollback left the old bytes behind an unusable
# new unit. Snapshot the exact platform owner before activation and restore it
# without invoking the previous launcher (old launchers may not implement the
# modern `service` command at all).
service_state="$download_tmp/service-state"
mkdir -p "$service_state"
service_kind=none
service_path=""
service_scope=gui
service_was_present=0
service_was_running=0
service_was_enabled=0
wsl_launcher=""
wsl_launcher_was_present=0
config_path="$HOME/.duckterm/config.json"
config_was_present=0

if [ -f "$config_path" ]; then
  cp -p "$config_path" "$service_state/config.json"
  config_was_present=1
fi
if [ "$cli_was_present" -eq 1 ]; then
  cp -pP "$cli_path" "$service_state/duckterm-web.cli"
fi
if [ -n "$cli_profile_path" ] && [ -f "$cli_profile_path" ]; then
  cp -p "$cli_profile_path" "$service_state/cli-profile"
  cli_profile_was_present=1
fi

systemctl_web() {
  if [ "$(id -u)" -eq 0 ]; then systemctl "$@"; else systemctl --user "$@"; fi
}

# PIDs of foreground DuckTerm Web processes owned by this app dir. Argv alone
# is not a reliable key: an instance launched with `cd app && node duckterm.mjs`
# shows a relative script path in ps. /proc/<pid>/cwd is authoritative on the
# no-init Linux hosts where the foreground service kind applies.
fg_owner_pids() {
  for _pid in $(pgrep -f 'duckterm\.mjs|dev-bridge\.mjs' 2>/dev/null); do
    # Only ever target the launcher/bridge themselves — both are node. A
    # viewer or editor that merely mentions the script in argv while sitting
    # in the app dir (vim duckterm.mjs, less, tail -f, grep ...) must never
    # enter the kill set.
    case "$(readlink "/proc/$_pid/exe" 2>/dev/null)" in
      */node|*/nodejs) ;;
      *) continue ;;
    esac
    # cwd catches relative-argv instances; it may point at the previous
    # install's rollback dir (readlink appends " (deleted)" once that dir is
    # gone), so match the backup path as a prefix too.
    case "$(readlink "/proc/$_pid/cwd" 2>/dev/null)" in
      "$APP_DIR"|"$APP_DIR"/*|"$backup"*) printf '%s\n' "$_pid"; continue ;;
    esac
    # cmdline catches absolute-argv instances launched from any cwd.
    case "$(tr '\0' ' ' <"/proc/$_pid/cmdline" 2>/dev/null)" in
      *"$APP_DIR/"*) printf '%s\n' "$_pid" ;;
    esac
  done
}

if [ "$OS" = darwin ]; then
  service_kind=launchd
  service_path="$HOME/Library/LaunchAgents/com.duckterm.web.plist"
  if [ -f "$service_path" ]; then
    cp -p "$service_path" "$service_state/com.duckterm.web.plist"
    service_was_present=1
  fi
  if /bin/launchctl print "gui/$(id -u)/com.duckterm.web" >/dev/null 2>&1; then
    service_was_running=1
    service_scope=gui
  elif /bin/launchctl print "user/$(id -u)/com.duckterm.web" >/dev/null 2>&1; then
    service_was_running=1
    service_scope=user
  fi
elif grep -Eqi 'microsoft|wsl' /proc/sys/kernel/osrelease /proc/version 2>/dev/null &&
  [ "$(cat /proc/1/comm 2>/dev/null || true)" != systemd ]; then
  service_kind=sysv
  service_path=/etc/init.d/duckterm-web
  if [ -f "$service_path" ]; then
    cp -p "$service_path" "$service_state/duckterm-web.init"
    service_was_present=1
    "$service_path" status >/dev/null 2>&1 && service_was_running=1 || true
    service_was_enabled=1
  fi
  appdata=$(cmd.exe /d /c 'echo %APPDATA%' 2>/dev/null | tr -d '\r' | tail -n 1 || true)
  if [ -n "$appdata" ]; then
    wsl_appdata=$(wslpath -u "$appdata" 2>/dev/null || true)
    if [ -n "$wsl_appdata" ]; then
      wsl_launcher="$wsl_appdata/Microsoft/Windows/Start Menu/Programs/Startup/DuckTerm-Web.cmd"
      if [ -f "$wsl_launcher" ]; then
        cp -p "$wsl_launcher" "$service_state/DuckTerm-Web.cmd"
        wsl_launcher_was_present=1
      fi
    fi
  fi
elif [ "$(cat /proc/1/comm 2>/dev/null || true)" != systemd ] ||
  ! command -v systemctl >/dev/null 2>&1; then
  # Container / no-init Linux (PID 1 = tini, sh, ...). While systemd is
  # offline, `systemctl enable` still succeeds (it only writes symlinks) but
  # nothing can ever start the unit; the install would then time out its
  # health check and roll back with no explanation. Treat foreground as the
  # first-class service kind: the container's own supervisor is the boot
  # persistence layer, and the install validates the package by running a
  # temporary real instance instead of pretending a service manager exists.
  service_kind=foreground
  service_path="$APP_DIR/run.sh"
  [ -n "$(fg_owner_pids)" ] && service_was_running=1 || true
else
  service_kind=systemd
  if [ "$(id -u)" -eq 0 ]; then
    service_path=/etc/systemd/system/duckterm-web.service
  else
    service_path="$HOME/.config/systemd/user/duckterm-web.service"
  fi
  if [ -f "$service_path" ]; then
    cp -p "$service_path" "$service_state/duckterm-web.service"
    service_was_present=1
  fi
  systemctl_web is-active --quiet duckterm-web >/dev/null 2>&1 && service_was_running=1 || true
  systemctl_web is-enabled --quiet duckterm-web >/dev/null 2>&1 && service_was_enabled=1 || true
fi

restart_previous_service() {
  case "$service_kind" in
    launchd) /bin/launchctl bootstrap "$service_scope/$(id -u)" "$service_path" >/dev/null 2>&1 ;;
    systemd) systemctl_web start duckterm-web >/dev/null 2>&1 ;;
    sysv) "$service_path" start >/dev/null 2>&1 ;;
    *) return 0 ;;
  esac
}

restore_cli_exposure() {
  rm -f "$cli_path"
  if [ "$cli_was_present" -eq 1 ]; then
    mkdir -p "$cli_bin_dir"
    cp -pP "$service_state/duckterm-web.cli" "$cli_path"
  fi
  if [ -n "$cli_profile_path" ]; then
    if [ "$cli_profile_was_present" -eq 1 ]; then
      mkdir -p "$(dirname "$cli_profile_path")"
      cp -p "$service_state/cli-profile" "$cli_profile_path"
    else
      rm -f "$cli_profile_path"
    fi
  fi
}

install_cli_exposure() {
  mkdir -p "$cli_bin_dir"
  cli_tmp=$(mktemp "${cli_path}.tmp.XXXXXX") || return 1
  {
    printf '#!/bin/sh\n%s\n' "$cli_marker"
    printf 'exec %s %s "$@"\n' "$(shell_quote "$NODE")" "$(shell_quote "$APP_DIR/duckterm.mjs")"
  } >"$cli_tmp" || { rm -f "$cli_tmp"; return 1; }
  chmod 0755 "$cli_tmp" || { rm -f "$cli_tmp"; return 1; }
  mv "$cli_tmp" "$cli_path" || { rm -f "$cli_tmp"; return 1; }

  [ -n "$cli_profile_path" ] || return 0
  mkdir -p "$(dirname "$cli_profile_path")" || return 1
  profile_tmp=$(mktemp "${cli_profile_path}.tmp.XXXXXX") || return 1
  if [ -f "$cli_profile_path" ]; then
    awk '
      $0 == "# >>> DuckTerm Web CLI >>>" { skipping=1; next }
      $0 == "# <<< DuckTerm Web CLI <<<" { skipping=0; next }
      !skipping { print }
    ' "$cli_profile_path" >"$profile_tmp" || { rm -f "$profile_tmp"; return 1; }
  fi
  {
    printf '\n# >>> DuckTerm Web CLI >>>\n'
    if [ "$cli_profile_kind" = fish ]; then
      printf 'fish_add_path --global --move %s\n' "$(shell_quote "$cli_bin_dir")"
    else
      quoted_cli_bin=$(shell_quote "$cli_bin_dir")
      printf 'case ":$PATH:" in *:%s:*) ;; *) PATH=%s:$PATH; export PATH ;; esac\n' \
        "$quoted_cli_bin" "$quoted_cli_bin"
    fi
    printf '# <<< DuckTerm Web CLI <<<\n'
  } >>"$profile_tmp" || { rm -f "$profile_tmp"; return 1; }
  mv "$profile_tmp" "$cli_profile_path" || { rm -f "$profile_tmp"; return 1; }
}

# Stop the exact existing owner before replacing application bytes. Ordinary
# Unix filesystems allow renaming a directory whose scripts are still mapped,
# but WSL1's wslfs can reject it with EPERM. More importantly, stopping first
# gives every platform one lifecycle contract and prevents old code from
# racing the newly registered owner during activation.
if [ "$service_was_running" -eq 1 ]; then
  # Register stop intent BEFORE issuing the stop command so a signal arriving
  # between stop completion and the next statement still restarts the previous owner.
  service_stopped=1
  case "$service_kind" in
    launchd)
      /bin/launchctl bootout "$service_scope/$(id -u)/com.duckterm.web" >/dev/null 2>&1 ||
        die "could not stop the previous launchd owner"
      ;;
    systemd)
      systemctl_web stop duckterm-web >/dev/null 2>&1 ||
        die "could not stop the previous systemd owner"
      ;;
    sysv)
      "$service_path" stop >/dev/null 2>&1 ||
        die "could not stop the previous SysV owner"
      ;;
    foreground)
      # Kill the cwd-derived pid set: the launcher (duckterm.mjs) spawns
      # dev-bridge.mjs as the child that owns the listening socket, and either
      # may appear in ps with a relative script path. Leaving the bridge alive
      # would keep the port held and turn the health check into a false green.
      fg_pids=$(fg_owner_pids)
      [ -n "$fg_pids" ] || die "could not stop the previous foreground owner"
      kill $fg_pids 2>/dev/null || true
      for _ in 1 2 3 4 5; do
        [ -z "$(fg_owner_pids)" ] && break
        sleep 1
      done
      [ -z "$(fg_owner_pids)" ] || die "could not stop the previous foreground owner"
      ;;
  esac
fi

rollback_restore() {
  [ "$rollback_done" -eq 0 ] || return 0
  trap '' HUP INT TERM
  set +e
  warn "installation did not become healthy; restoring the previous application"
  case "$service_kind" in
    launchd)
      /bin/launchctl bootout "gui/$(id -u)/com.duckterm.web" >/dev/null 2>&1 || true
      /bin/launchctl bootout "user/$(id -u)/com.duckterm.web" >/dev/null 2>&1 || true
      rm -f "$service_path"
      ;;
    systemd)
      systemctl_web stop duckterm-web >/dev/null 2>&1 || true
      systemctl_web disable duckterm-web >/dev/null 2>&1 || true
      rm -f "$service_path"
      systemctl_web daemon-reload >/dev/null 2>&1 || true
      ;;
    sysv)
      [ ! -x "$service_path" ] || "$service_path" stop >/dev/null 2>&1 || true
      update-rc.d -f duckterm-web remove >/dev/null 2>&1 || true
      rm -f "$service_path"
      [ -z "$wsl_launcher" ] || rm -f "$wsl_launcher"
      ;;
    foreground)
      # Stop whatever health-check instance is still attached to the app dir;
      # $!-derived pgids are unreliable here (setsid may have forked).
      rollback_fg_pids=$(fg_owner_pids)
      [ -z "$rollback_fg_pids" ] || kill $rollback_fg_pids 2>/dev/null || true
      ;;
  esac
  if [ "$had_previous_app" -eq 0 ] || [ -d "$backup" ]; then
    rm -rf "$APP_DIR"
    if [ -e "$APP_DIR" ]; then
      warn "ROLLBACK INCOMPLETE: could not clear $APP_DIR; previous application preserved at $backup"
    elif [ -d "$backup" ]; then
      mv "$backup" "$APP_DIR"
    fi
  fi

  restore_cli_exposure

  mkdir -p "$(dirname "$config_path")"
  if [ "$config_was_present" -eq 1 ]; then
    cp -p "$service_state/config.json" "$config_path"
  else
    rm -f "$config_path"
  fi

  case "$service_kind" in
    launchd)
      if [ "$service_was_present" -eq 1 ]; then
        mkdir -p "$(dirname "$service_path")"
        cp -p "$service_state/com.duckterm.web.plist" "$service_path"
        if [ "$service_was_running" -eq 1 ]; then
          /bin/launchctl bootstrap "$service_scope/$(id -u)" "$service_path" >/dev/null 2>&1 ||
            warn "ROLLBACK INCOMPLETE: previous launchd owner did not restart"
        fi
      fi
      ;;
    systemd)
      if [ "$service_was_present" -eq 1 ]; then
        mkdir -p "$(dirname "$service_path")"
        cp -p "$service_state/duckterm-web.service" "$service_path"
      fi
      systemctl_web daemon-reload >/dev/null 2>&1 || true
      if [ "$service_was_enabled" -eq 1 ]; then
        systemctl_web enable duckterm-web >/dev/null 2>&1 ||
          warn "ROLLBACK INCOMPLETE: previous systemd owner was not re-enabled"
      fi
      if [ "$service_was_running" -eq 1 ]; then
        systemctl_web start duckterm-web >/dev/null 2>&1 ||
          warn "ROLLBACK INCOMPLETE: previous systemd owner did not restart"
      fi
      ;;
    sysv)
      if [ "$service_was_present" -eq 1 ]; then
        cp -p "$service_state/duckterm-web.init" "$service_path"
        chmod 0755 "$service_path"
        [ "$service_was_enabled" -eq 0 ] || update-rc.d duckterm-web defaults >/dev/null 2>&1 || true
        [ "$service_was_running" -eq 0 ] || "$service_path" start >/dev/null 2>&1 ||
          warn "ROLLBACK INCOMPLETE: previous SysV owner did not restart"
      fi
      if [ "$wsl_launcher_was_present" -eq 1 ] && [ -n "$wsl_launcher" ]; then
        mkdir -p "$(dirname "$wsl_launcher")"
        cp -p "$service_state/DuckTerm-Web.cmd" "$wsl_launcher"
      fi
      ;;
    foreground)
      if [ "$service_was_running" -eq 1 ]; then
        # The restored app dir is the previous version, which may predate
        # run.sh — do not point at a file that might not exist.
        warn "ROLLBACK INCOMPLETE: restart your previous foreground instance with your supervisor"
      fi
      ;;
  esac

  if [ "$homebrew_was_running" -eq 1 ] && [ -n "$homebrew_bin" ]; then
    "$homebrew_bin" services start duckterm-web >/dev/null 2>&1 || true
  fi

  if [ "$service_was_running" -eq 1 ] && [ "$service_kind" != foreground ]; then
    rb_node="${NODE:-${SYS_NODE:-}}"
    if node_supported "$APP_DIR/node/node"; then rb_node="$APP_DIR/node/node"; fi
    if [ -n "$rb_node" ] && node_supported "$rb_node"; then
      rb_host=$("$rb_node" -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).host" "$config_path" 2>/dev/null || echo 127.0.0.1)
      rb_port=$("$rb_node" -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).port" "$config_path" 2>/dev/null || echo 1420)
      rb_base=$(probe_base_url_for_bind "$rb_host" "$rb_port")
      rb_ver=$("$rb_node" -p "require(process.argv[1]).version" "$APP_DIR/package.json" 2>/dev/null || echo "")
      rb_ok=0
      for _ in 1 2 3 4 5; do
        if [ -n "$rb_ver" ] && probe_expected_runtime "$rb_base" "$rb_ver" "$rb_node"; then
          rb_ok=1
          break
        fi
        if [ -z "$rb_ver" ] && curl -q -g --noproxy '*' -kfsS --max-time 2 "$rb_base/" >/dev/null 2>&1; then
          rb_ok=1
          break
        fi
        sleep 1
      done
      [ "$rb_ok" -eq 1 ] || warn "ROLLBACK VERIFY FAILED: restored service did not report expected identity on $rb_base"
    fi
  fi
  rollback_done=1
}

rollback() {
  rollback_restore
  exit 1
}

if [ -e "$APP_DIR" ]; then had_previous_app=1; fi
rm -rf "$backup"
activation_started=1
if [ -e "$APP_DIR" ]; then mv "$APP_DIR" "$backup"; fi
mv "$stage" "$APP_DIR"
stage="$APP_DIR.__activated__"
activated=1
if node_supported "$APP_DIR/node/node"; then NODE="$APP_DIR/node/node"; else NODE="$SYS_NODE"; fi
node_supported "$NODE" || rollback

# Optional, explicit migration for a private/direct build on a Mac that was
# previously supervised by Homebrew. It runs only after the new app directory
# is activated, so a filesystem activation failure cannot strand the existing
# service. A later health failure removes the new app-owned LaunchAgent and
# restores the previously-running Homebrew owner.
if [ "$OS" = darwin ] && [ "${DUCKTERM_MIGRATE_HOMEBREW:-}" = 1 ]; then
  if [ -n "$homebrew_bin" ]; then
    if /bin/launchctl print "gui/$(id -u)/sh.brew.duckterm-web" >/dev/null 2>&1 \
      || /bin/launchctl print "user/$(id -u)/sh.brew.duckterm-web" >/dev/null 2>&1 \
      || /bin/launchctl print "gui/$(id -u)/homebrew.mxcl.duckterm-web" >/dev/null 2>&1 \
      || /bin/launchctl print "user/$(id -u)/homebrew.mxcl.duckterm-web" >/dev/null 2>&1; then
      homebrew_was_running=1
    fi
    if ! "$homebrew_bin" services stop duckterm-web >/dev/null 2>&1; then
      warn "could not stop the Homebrew-owned DuckTerm Web service"
      rollback
    fi
  fi
fi

install_cli_exposure || rollback

if [ "${DUCKTERM_NO_SERVICE:-}" = 1 ]; then
  install_committed=1
  rm -rf "$backup"
  say "installed v$package_version to $APP_DIR (service registration skipped)"
  say "CLI: $cli_path"
  [ -z "$cli_profile_path" ] || say "PATH registration: $cli_profile_path (open a new shell)"
  say "run: $NODE $APP_DIR/duckterm.mjs foreground --lan"
  exit 0
fi

if [ "$service_kind" = foreground ]; then
  config_path="$HOME/.duckterm/config.json"
  run_sh="$APP_DIR/run.sh"
  # Reconcile and resolve the effective bind host/port ONCE using the staged
  # service-manager so run.sh, pre-occupancy check, runtime probe, and owner
  # verification ALWAYS target the exact same host/port/scheme (preserving a
  # saved custom port or ::1 bind, while honoring explicit DUCKTERM_EXPOSE /
  # DUCKTERM_PORT overrides and defaulting fresh containers to 0.0.0.0:1420).
  FG_HOST_OVERRIDE=""
  [ "${DUCKTERM_EXPOSE:-}" = 1 ] && FG_HOST_OVERRIDE="0.0.0.0"
  FG_PORT_OVERRIDE="${DUCKTERM_PORT:-}"
  _fg_resolved=$(DUCKTERM_INSTALL_HOST="$FG_HOST_OVERRIDE" DUCKTERM_INSTALL_PORT="$FG_PORT_OVERRIDE" \
    "$NODE" --input-type=module - "$APP_DIR" "$config_path" <<'NODEJS'
import { join } from "node:path";
import { pathToFileURL } from "node:url";
const [appDir, cfgPath] = process.argv.slice(2);
const sm = await import(pathToFileURL(join(appDir, "service-manager.mjs")).href);
const existing = sm.readBridgeConfig(cfgPath, { host: "0.0.0.0", port: 1420 });
const host = process.env.DUCKTERM_INSTALL_HOST || existing.host || "0.0.0.0";
const rawPort = process.env.DUCKTERM_INSTALL_PORT;
let port = existing.port || 1420;
if (rawPort) {
  if (!/^[0-9]+$/u.test(rawPort) || Number(rawPort) < 1 || Number(rawPort) > 65535) {
    throw new Error(`invalid DUCKTERM_PORT: ${rawPort}`);
  }
  port = Number(rawPort);
}
const saved = sm.writeBridgeConfig({
  host,
  port,
  distPath: `${appDir}/dist`,
  bridgeEntry: `${appDir}/dev-bridge.mjs`,
}, cfgPath);
process.stdout.write(`${saved.host}\t${saved.port}\n`);
NODEJS
  ) || rollback
  fg_host=$(printf '%s' "$_fg_resolved" | awk -F '\t' '{print $1}')
  config_port=$(printf '%s' "$_fg_resolved" | awk -F '\t' '{print $2}')
  [ -n "$fg_host" ] && [ -n "$config_port" ] || rollback
  fg_probe_base=$(probe_base_url_for_bind "$fg_host" "$config_port")
  case "$fg_probe_base" in
    https://*) fg_probe_alt="http://${fg_probe_base#https://}" ;;
    http://*) fg_probe_alt="https://${fg_probe_base#http://}" ;;
    *) fg_probe_alt="" ;;
  esac
  {
    printf '#!/bin/sh\n'
    printf '# DuckTerm Web entry for hosts without an init supervisor (containers).\n'
    printf '# Wire this into the container supervisor for boot persistence, e.g.\n'
    printf '#   docker CMD / compose command: ["%s"]\n' "$run_sh"
    printf '#   ad hoc: setsid nohup %s >/var/log/duckterm-web.log 2>&1 &\n' "$run_sh"
    printf 'cd %s || exit 1\n' "$(shell_quote "$APP_DIR")"
    printf 'export DUCKTERM_BRIDGE_HOST="${DUCKTERM_BRIDGE_HOST:-0.0.0.0}"\n'
    printf 'exec %s %s foreground --config %s\n' "$(shell_quote "$NODE")" "$(shell_quote "$APP_DIR/duckterm.mjs")" "$(shell_quote "$config_path")"
  } >"$run_sh"
  chmod 0755 "$run_sh"
  # Health-check the real application: launch a temporary foreground instance,
  # probe it, stop it. This proves the package runs on this machine without
  # pretending an init system exists.
  # The health check is only honest if it can see OUR instance. A lingering
  # listener (an unstopped previous owner, or an unrelated process) would
  # answer the probe and green-light an install that never ran.
  if curl -q -g --noproxy '*' -kfsS --max-time 2 "$fg_probe_base/" >/dev/null 2>&1 ||
    { [ -n "$fg_probe_alt" ] && curl -q -g --noproxy '*' -kfsS --max-time 2 "$fg_probe_alt/" >/dev/null 2>&1; }; then
    warn "endpoint $fg_probe_base is already served by another process; cannot health-check the new install"
    rollback
  fi
  mkdir -p "$HOME/.duckterm"
  chmod 0700 "$HOME/.duckterm" 2>/dev/null || true
  fg_log="$HOME/.duckterm/web-install-health.log"
  fg_started_ms=$("$NODE" -p "Date.now()" 2>/dev/null || echo 0)
  setsid "$run_sh" >>"$fg_log" 2>&1 &
  [ -n "$package_bridge_build" ] || say "note: package has no bridge-build-id.json; verifying via version, startup time, and foreground owner PID"
  healthy=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if probe_expected_runtime "$fg_probe_base" "$package_version" "$NODE" "$package_bridge_build" "$fg_started_ms" &&
      probe_service_owner "$fg_probe_base" "$config_port" "$NODE" "$APP_DIR" foreground "$(fg_owner_pids)" "$package_version" "$package_bridge_build" "$fg_started_ms"; then
      healthy=1
      break
    fi
    sleep 1
  done
  # Tear the temporary instance down to zero before declaring success: a
  # lingering listener would race (and mask) the real supervisor's instance.
  # Do not signal the recorded $! process group: setsid forks when the
  # background child already leads a group, so that pgid can be dead while
  # the instance lives on under a subreaper. The cwd-derived pid set is the
  # authoritative handle.
  fg_pids=$(fg_owner_pids)
  [ -z "$fg_pids" ] || kill $fg_pids 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    [ -z "$(fg_owner_pids)" ] && break
    sleep 1
  done
  fg_pids=$(fg_owner_pids)
  if [ -n "$fg_pids" ]; then
    kill -KILL $fg_pids 2>/dev/null || true
    sleep 1
  fi
  [ -z "$(fg_owner_pids)" ] || warn "temporary health-check instance did not exit; stop it before starting the supervisor"
  [ "$healthy" -eq 1 ] || rollback
  install_committed=1
  rm -rf "$backup"
  say "installed DuckTerm Web v$package_version (validated with a temporary foreground instance; log: $fg_log)"
  say "CLI: $cli_path"
  [ -z "$cli_profile_path" ] || say "PATH registration: $cli_profile_path (open a new shell)"
  say "PID 1 is $(cat /proc/1/comm 2>/dev/null || echo unknown), not systemd: boot persistence is delegated to your container supervisor"
  say "start now: setsid nohup $run_sh >/var/log/duckterm-web.log 2>&1 &"
  say "persist:   point the container supervisor (docker CMD / compose / s6) at $run_sh"
  exit 0
fi

# Preserve an existing bind/port unless the operator explicitly overrides it.
install_activate_ms=$("$NODE" -p "Date.now()" 2>/dev/null || echo 0)
HOST_OVERRIDE=""
[ "${DUCKTERM_EXPOSE:-}" = 1 ] && HOST_OVERRIDE="0.0.0.0"
PORT_OVERRIDE="${DUCKTERM_PORT:-}"
DUCKTERM_INSTALL_HOST="$HOST_OVERRIDE" DUCKTERM_INSTALL_PORT="$PORT_OVERRIDE" \
  "$NODE" --input-type=module - "$APP_DIR" "$NODE" <<'NODEJS' || rollback
import { join } from "node:path";
import { pathToFileURL } from "node:url";
const [appDir, nodePath] = process.argv.slice(2);
const sm = await import(pathToFileURL(join(appDir, "service-manager.mjs")).href);
const existing = sm.readBridgeConfig(undefined, { host: "127.0.0.1", port: 1420 });
const host = process.env.DUCKTERM_INSTALL_HOST || existing.host || "127.0.0.1";
const port = Number(process.env.DUCKTERM_INSTALL_PORT || existing.port || 1420);
const result = sm.installService({
  nodePath,
  bridgeEntry: `${appDir}/dev-bridge.mjs`,
  launcherEntry: `${appDir}/duckterm.mjs`,
  distPath: `${appDir}/dist`,
  workdir: appDir,
  port,
  host,
  forceReconcile: true,
});
if (!result.ok) throw new Error(result.error || "service_install_failed");
if (result.reloadNeeded) {
  const restarted = sm.restartService();
  if (!restarted.ok) throw new Error(restarted.error || "service_restart_failed");
}
NODEJS

config_host=$("$NODE" -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).host" "$HOME/.duckterm/config.json" 2>/dev/null || echo 127.0.0.1)
config_port=$("$NODE" -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).port" "$HOME/.duckterm/config.json" 2>/dev/null || echo 1420)
probe_base=$(probe_base_url_for_bind "$config_host" "$config_port")
[ -n "$package_bridge_build" ] || say "note: package has no bridge-build-id.json; verifying via version, startup time, and service owner PID"
healthy=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if probe_expected_runtime "$probe_base" "$package_version" "$NODE" "$package_bridge_build" "$install_activate_ms"; then
    _svc_json=$("$NODE" "$APP_DIR/duckterm.mjs" service status --json 2>/dev/null || true)
    _owner_pids=$("$NODE" -e '
try {
  const s = JSON.parse(process.argv[1]);
  if (s && s.running === true && s.health?.ok === true && s.health?.unmanaged_listener !== true) {
    const pids = (s.service_modes || [])
      .filter((m) => m && m.running === true && Number.isInteger(m.pid) && m.pid > 0)
      .map((m) => m.pid);
    process.stdout.write(pids.join(","));
    process.exit(0);
  }
} catch {}
process.exit(1);
' "$_svc_json") || _owner_pids=""
    if [ -n "$_svc_json" ] && [ -n "$_owner_pids" ] && probe_service_owner "$probe_base" "$config_port" "$NODE" "$APP_DIR" managed "$_owner_pids" "$package_version" "$package_bridge_build" "$install_activate_ms"; then
      healthy=1
      break
    fi
  fi
  sleep 1
done
[ "$healthy" -eq 1 ] || rollback
install_committed=1
rm -rf "$backup"
say "CLI: $cli_path"
[ -z "$cli_profile_path" ] || say "PATH registration: $cli_profile_path (open a new shell)"
say "installed DuckTerm Web v$package_version; service is healthy and auto-start is enabled"
"$NODE" "$APP_DIR/duckterm.mjs" status
