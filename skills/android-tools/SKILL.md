---
name: android-tools
description: "Invoke this skill before running shell scanners on OPX Damm (Android): lists the bundled arm64 tools, data files and wordlists, explains the recording proxy, and shows how to handle Android limits (no root, no Python, no /etc/resolv.conf DNS) so nmap, nuclei, httpx, ffuf and curl work on the phone."
---

# android-tools: bundled tools on the OPX Damm Android app

OPX Damm runs the engine on the phone itself. The shell is Android
`/system/bin/sh`; `bash` is a shim to `sh`, so `bash -c` commands work, but
bash-only syntax (arrays, `[[ ]]`, process substitution) can fail.

The tools below are installed in the app. Run them by name; each name is a
wrapper in `$HOME/bin` that executes the bundled arm64 binary from the app's
native library directory.

## Installed tools

| Tool | Use |
|---|---|
| `nmap` | port and service scan (connect scan only, see limits) |
| `nuclei` | template scanning; templates are bundled (v10.5.4) and found through `NUCLEI_TEMPLATES_DIR` |
| `subfinder` | passive subdomain enumeration |
| `httpx` | HTTP probing, status/title/tech fingerprint |
| `dnsx` | DNS resolution and record queries |
| `katana` | web crawler |
| `tlsx` | TLS certificate and SAN inspection |
| `ffuf` | web content and parameter fuzzing |
| `gobuster` | directory/DNS brute force |
| `curl` | raw HTTP requests |
| `jq` | JSON processing |
| `nc`, `socat` | raw TCP/UDP connections, listeners on high ports |
| `xxd` | hex dump |
| `rg` | fast text search |

Data paths (environment variables are set for every shell):

- `$ARTEX_TOOLS_DIR` – app tools directory (`files/tools`)
- `$NMAPDIR` – nmap data: services, service probes, NSE scripts and libraries
- `$NUCLEI_TEMPLATES_DIR` – bundled nuclei templates. Do **not** run
  `-update-templates`; pass `-duc` so nuclei does not check for updates.
- `$ARTEX_WORDLISTS` – `common.txt`, `raft-small-words.txt`, `subdomains.txt`

## Fetching JS, payloads and POST requests

There is no browser and no Node on the phone. To read JavaScript bundles, API
clients, source maps or JSON:

- Call `WebFetch` on the `.js` / `.css` / `.map` URL directly. OPX Damm allows
  these static-asset URLs and returns the raw text (through the recording
  proxy). Save the text with `Write` or `curl`, then search it for endpoints
  and payload fields with `rg`/`Grep`.
- Use `Bash` + `curl` for POST/PUT/DELETE, custom headers, cookies and
  JSON bodies. Include the body as `-d`/`--data` or `-H 'Content-Type: ...'`.
- If `bash` or `curl` is missing, the app is older than v1.0.6 (OPX Damm
  `opx-v6`). Tell the operator to install the newest APK.

## Network path and DNS (important)

All agent shell commands inherit `HTTP_PROXY` / `HTTPS_PROXY` pointing to the
engine's recording proxy on `127.0.0.1:8788`, and the CA variables
(`SSL_CERT_FILE`, `CURL_CA_BUNDLE`) that make the proxy's certificate trusted.
The proxy resolves hostnames through Android's own DNS. HTTP(S) tools that
honor the proxy environment (curl; check per tool) therefore reach targets by
hostname normally, and their traffic is captured as evidence.

Android has no `/etc/resolv.conf`. Static Linux binaries that resolve hostnames
themselves (nmap, dnsx, subfinder, and any tool that ignores the proxy) fail
with `no such host` or `lookup ... :53: connection refused`. When that happens:

1. Resolve the name once (for example `dnsx -d example.com -r 8.8.8.8` or the
   engine's WebFetch / HTTP custom tool), then pass the **IP address** to the
   tool.
2. Or pass an explicit resolver where the tool supports it: ProjectDiscovery
   tools accept `-r 1.1.1.1,8.8.8.8` (`dnsx`, `subfinder`, `httpx`, `nuclei`);
   `nmap` accepts `--dns-servers 8.8.8.8` for its DNS lookups.
3. Do not retry a failing lookup repeatedly with many flags — record the
   block and use the IP path instead.

Example:

```sh
dnsx -d example.com -r 1.1.1.1 -silent          # resolve first
curl -sS -o page.html https://example.com/       # proxied, hostname works
ffuf -u https://example.com/FUZZ -w "$ARTEX_WORDLISTS/common.txt" -of json -o ffuf.json
nmap -sT -sV -p 80,443 --dns-servers 1.1.1.1 93.184.216.34 -oX nmap-out.xml
nuclei -u https://example.com -jsonl -o nuclei-out.jsonl -duc -ni -nc
```

## Hard limits (non-root Android)

- **No raw sockets.** `nmap` must use TCP connect scan (`-sT`). SYN scan
  (`-sS`), UDP scan (`-sU`), OS detection (`-O`) and ARP discovery fail or
  need root. Service detection (`-sV`) and most NSE scripts work with
  `-sT -sV`.
- **No Python, Perl, Java or Docker.** `sqlmap`, `nikto`, `bbot`, `ghidra`,
  `jadx`, `hydra` and `hashcat` are not installed. Do not call them. Use
  `curl`/`httpx`/`ffuf`/`nuclei` or the engine's own HTTP and web tools.
- **No GPU hashing.** CPU-only work only; do not look for `hashcat`/`ocl`.
- **Low ports cannot be bound.** Listeners (`nc`, `socat`) must use ports
  above 1023. Raw packet capture (`tcpdump`) is not bundled.
- **Only apps' own storage is writable.** Keep outputs in the task working
  directory (relative paths) so `ingest_scan_output` can read them.

## Evidence workflow

Write raw scanner output to files and ingest it with `ingest_scan_output`
instead of reading it into context:

| Tool | Output flags | Format |
|---|---|---|
| nmap | `-oX nmap-out.xml` | `nmap-xml` |
| nuclei | `-jsonl -o nuclei-out.jsonl -duc` | `nuclei-jsonl` |
| httpx | `-json -o httpx-out.json` | `httpx-jsonl` |
| ffuf | `-of json -o ffuf-out.json` | `ffuf-json` |

Template hits and scanner output are leads, not findings. Reproduce a result
through the recording proxy and bind the captured request/response before
reporting it (see `finding-evidence` and `nuclei-scan`).
