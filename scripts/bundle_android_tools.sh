#!/usr/bin/env bash
# Downloads the arm64 tools, nmap data, wordlists and nuclei templates that ship
# inside OPX Damm and stages them into the Android build tree:
#   - executables -> android/app/src/main/jniLibs/arm64-v8a/lib<tool>.so
#     (Android extracts these to nativeLibraryDir, the only directory an app may
#     execute from since Android 10)
#   - data files  -> android/app/src/main/assets/tools/... (extracted by the app
#     into its private files/tools directory on first start)
# All binaries are verified as static AArch64 ELF files before use.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JNI="$ROOT/android/app/src/main/jniLibs/arm64-v8a"
ASSETS="$ROOT/android/app/src/main/assets/tools"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

STATIC_TAG="v20261208.0"
NMAP_VERSION="7.99"
NUCLEI_TEMPLATES_VERSION="v10.5.4"
RIPGREP_TAG="16.0.0"
SECLISTS="https://raw.githubusercontent.com/danielmiessler/SecLists/master"

log() { printf '[tools] %s\n' "$*"; }
die() { printf '[tools] ERROR: %s\n' "$*" >&2; exit 1; }

fetch() { # url dest
  curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1" || die "download failed: $1"
}

# elf_ok <file> <static|dynamic>: checks ELF magic and e_machine == AArch64;
# for "static" also requires that no PT_INTERP program header exists.
elf_ok() {
  local f="$1" want="${2:-static}" magic machine
  magic=$(od -An -tx1 -N4 "$f" | tr -d ' \n')
  [ "$magic" = "7f454c46" ] || return 1
  machine=$(od -An -tx1 -j18 -N2 "$f" | tr -d ' \n')
  [ "$machine" = "b700" ] || return 1
  if [ "$want" = "static" ]; then
    if readelf -l "$f" 2>/dev/null | grep -q INTERP; then return 1; fi
  fi
  return 0
}

install_bin() { # name file
  local name="$1" src="$2" size
  elf_ok "$src" static || die "$name is not a static AArch64 ELF: $(file -b "$src" 2>/dev/null || echo '?')"
  size=$(du -h "$src" | cut -f1)
  install -m 0755 "$src" "$JNI/lib${name}.so"
  log "bin  $name ($size)"
}

install_pd() { # name url
  local name="$1"
  local url="$2"
  local dir="$WORK/pd-$name"
  mkdir -p "$dir"
  fetch "$url" "$WORK/$name.zip"
  unzip -q -o "$WORK/$name.zip" -d "$dir"
  local bin
  bin=$(find "$dir" -type f -name "$name" | head -n 1)
  [ -n "$bin" ] || die "binary $name not found in $url"
  install_bin "$name" "$bin"
}

# Keep libartex.so when it was already built into jniLibs; drop only old tool libs.
mkdir -p "$JNI"
find "$JNI" -maxdepth 1 -type f -name 'lib*.so' ! -name 'libartex.so' -delete
rm -rf "$ASSETS"
mkdir -p "$ASSETS/nmap" "$ASSETS/wordlists" "$ASSETS/nuclei-templates"

# --- static base tools (whoisnian/static-binaries, Alpine-based, static) -------
for t in nmap curl jq nc socat xxd; do
  fetch "https://github.com/whoisnian/static-binaries/releases/download/${STATIC_TAG}/${t}_${STATIC_TAG}_linux_arm64" "$WORK/$t"
  install_bin "$t" "$WORK/$t"
done

# --- ProjectDiscovery tools (static Go binaries) -------------------------------
install_pd nuclei    "https://github.com/projectdiscovery/nuclei/releases/download/v3.11.1/nuclei_3.11.1_linux_arm64.zip"
install_pd subfinder "https://github.com/projectdiscovery/subfinder/releases/download/v2.17.0/subfinder_2.17.0_linux_arm64.zip"
install_pd httpx     "https://github.com/projectdiscovery/httpx/releases/download/v1.13.1/httpx_1.13.1_linux_arm64.zip"
install_pd dnsx      "https://github.com/projectdiscovery/dnsx/releases/download/v1.3.1/dnsx_1.3.1_linux_arm64.zip"
install_pd katana    "https://github.com/projectdiscovery/katana/releases/download/v1.9.0/katana_1.9.0_linux_arm64.zip"
install_pd tlsx      "https://github.com/projectdiscovery/tlsx/releases/download/v1.5.0/tlsx_1.5.0_linux_arm64.zip"

# --- fuzzers -------------------------------------------------------------------
mkdir -p "$WORK/ffuf" "$WORK/gobuster"
fetch "https://github.com/ffuf/ffuf/releases/download/v2.3.0/ffuf_2.3.0_linux_arm64.tar.gz" "$WORK/ffuf.tar.gz"
tar -xzf "$WORK/ffuf.tar.gz" -C "$WORK/ffuf"
install_bin ffuf "$WORK/ffuf/ffuf"

fetch "https://github.com/OJ/gobuster/releases/download/v3.8.2/gobuster_Linux_arm64.tar.gz" "$WORK/gobuster.tar.gz"
tar -xzf "$WORK/gobuster.tar.gz" -C "$WORK/gobuster"
install_bin gobuster "$WORK/gobuster/gobuster"

# --- ripgrep (for the agent's search tool) -------------------------------------
mkdir -p "$WORK/rg"
fetch "https://github.com/BurntSushi/ripgrep/releases/download/${RIPGREP_TAG}/ripgrep-${RIPGREP_TAG}-aarch64-unknown-linux-musl.tar.gz" "$WORK/rg.tar.gz"
tar -xzf "$WORK/rg.tar.gz" -C "$WORK/rg"
RG_BIN=$(find "$WORK/rg" -type f -name rg | head -n 1)
[ -n "$RG_BIN" ] || die "rg binary not found in ripgrep archive"
install_bin rg "$RG_BIN"

# --- nmap data files (services, probes, NSE scripts) ---------------------------
fetch "https://nmap.org/dist/nmap-${NMAP_VERSION}.tar.bz2" "$WORK/nmap-src.tar.bz2"
NMAP_ITEMS="nmap-services nmap-service-probes nmap-protocols nmap-mac-prefixes nmap-rpc nse_main.lua scripts nselib"
NMAP_PATHS=""
for item in $NMAP_ITEMS; do NMAP_PATHS="$NMAP_PATHS nmap-${NMAP_VERSION}/${item}"; done
# shellcheck disable=SC2086
tar -xjf "$WORK/nmap-src.tar.bz2" -C "$WORK" $NMAP_PATHS
cp -a "$WORK"/nmap-${NMAP_VERSION}/. "$ASSETS/nmap/"
log "nmap data: $(du -sh "$ASSETS/nmap" | cut -f1)"

# --- wordlists -----------------------------------------------------------------
fetch "$SECLISTS/Discovery/Web-Content/common.txt" "$ASSETS/wordlists/common.txt"
fetch "$SECLISTS/Discovery/Web-Content/raft-small-words.txt" "$ASSETS/wordlists/raft-small-words.txt"
fetch "$SECLISTS/Discovery/DNS/subdomains-top1million-20000.txt" "$ASSETS/wordlists/subdomains.txt"
log "wordlists: $(du -sh "$ASSETS/wordlists" | cut -f1)"

# --- nuclei templates ----------------------------------------------------------
fetch "https://github.com/projectdiscovery/nuclei-templates/archive/refs/tags/${NUCLEI_TEMPLATES_VERSION}.tar.gz" "$WORK/templates.tar.gz"
mkdir -p "$WORK/templates"
tar -xzf "$WORK/templates.tar.gz" -C "$WORK/templates"
TPL_DIR=$(find "$WORK/templates" -mindepth 1 -maxdepth 1 -type d | head -n 1)
[ -n "$TPL_DIR" ] || die "template directory not found"
cp -a "$TPL_DIR"/. "$ASSETS/nuclei-templates/"
log "templates: $(du -sh "$ASSETS/nuclei-templates" | cut -f1), files=$(find "$ASSETS/nuclei-templates" -type f | wc -l)"

log "staged tools: $(ls "$JNI" | tr '\n' ' ')"
log "total jniLibs: $(du -sh "$JNI" | cut -f1), assets/tools: $(du -sh "$ASSETS" | cut -f1)"
