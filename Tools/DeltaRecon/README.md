# Mintel Recon

Lightweight, self-hosted attack surface monitoring for bug bounty and authorized security testing. It runs from cron on a home server and sends **only what changed** to Telegram.

> **Authorized use only.** Scan only assets you own or are explicitly permitted to test. Read the program rules (rate limits, automation, required headers) before running it.

## Features

**`recon.sh`**: `subfinder → dnsx → httpx → (optional nuclei) → Telegram`
- New, returning, removed and status-code-changed subdomains
- Dangling CNAME (subdomain takeover candidate) detection
- Instant alerts for priority names, daily digest for the rest, weekly heartbeat
- Guards against broken scans and flapping status codes

**`recon_extra.sh`**

| Module | What it does | Touches the target? |
|---|---|---|
| `ct` | New certificate names from crt.sh | DNS lookups only |
| `gau` | Archived URLs for new hosts | No |
| `alterx` | Subdomain permutations (weekly) | Heavy DNS, plus HTTP on hits |
| `ep` | New endpoints, JS code changes, possible secrets on watched pages | Yes, HTTP |
| `all` | Runs all of the above | Yes |

## Requirements

Linux (GNU userland), Bash 4.3+, `curl`, `jq`, Go.

```bash
sudo apt install curl jq
go install github.com/projectdiscovery/subfinder/v2/cmd/subfinder@latest
go install github.com/projectdiscovery/dnsx/cmd/dnsx@latest
go install github.com/projectdiscovery/httpx/cmd/httpx@latest
go install github.com/projectdiscovery/alterx/cmd/alterx@latest        # alterx module
go install github.com/lc/gau/v2/cmd/gau@latest                         # gau module
go install github.com/projectdiscovery/nuclei/v3/cmd/nuclei@latest     # optional
```

Make sure ProjectDiscovery's `httpx` comes first in `PATH`; the Python package installs a command with the same name.

## What you need to provide

| Item | Required | Description |
|---|---|---|
| `TELEGRAM_TOKEN` | Yes | Create a bot with [@BotFather](https://t.me/BotFather) |
| `TELEGRAM_CHAT_ID` | Yes | Send your bot a message, then open `https://api.telegram.org/bot<TOKEN>/getUpdates` and read `chat.id` |
| `scope.txt` | Yes | One root domain per line (`example.com` or `*.example.com`) |
| `out_of_scope.txt` | No | Strings to exclude, one per line |
| `extra/watch_hosts.txt` | For `ep` | Hosts or URLs to watch (template created on first run) |
| subfinder API keys | No | Better coverage: `~/.config/subfinder/provider-config.yaml` |

**About `out_of_scope.txt`:** entries are plain substring matches. `dev.example.com` also excludes `api.dev.example.com`. Do not use `*.` wildcards, and **do not leave empty lines** (an empty line excludes everything).

## Installation

```bash
git clone https://github.com/<your-username>/mintel-recon.git ~/mintel
cd ~/mintel
cp .env.example .env && chmod 600 .env
cp scope.txt.example scope.txt
cp out_of_scope.txt.example out_of_scope.txt   # optional
nano .env scope.txt
bash recon.sh       # first run builds the baseline
```

To use another folder, set `MINTEL_DIR`. One folder per program works well.

## Usage

```bash
bash recon.sh
bash recon_extra.sh {ct|gau|alterx|ep|all}
```

Example crontab:

```cron
0 */4 * * *  /bin/bash $HOME/mintel/recon.sh >> $HOME/mintel/cron.log 2>&1
30 */6 * * * /bin/bash $HOME/mintel/recon_extra.sh ct  >> $HOME/mintel/cron.log 2>&1
0 2 * * *    /bin/bash $HOME/mintel/recon_extra.sh gau >> $HOME/mintel/cron.log 2>&1
0 3 * * 0    /bin/bash $HOME/mintel/recon_extra.sh alterx >> $HOME/mintel/cron.log 2>&1
0 */12 * * * /bin/bash $HOME/mintel/recon_extra.sh ep  >> $HOME/mintel/cron.log 2>&1
```

## Configuration

Edit the `SETTINGS` block at the top of each script.

| `recon.sh` | Default | Meaning |
|---|---|---|
| `MISS_THRESHOLD` | 3 | Missed full scans before "removed" |
| `DIGEST_HOUR` | 9 | Daily digest hour |
| `ALL_INSTANT` | 0 | Send everything immediately |
| `NUCLEI_ENABLED` | 0 | Run nuclei on new domains |
| `HEARTBEAT_DAYS` | 7 | Heartbeat interval |
| `HTTPX_THREADS` / `HTTPX_RL` | 10 / 5 | Concurrency / requests per second |
| `CONFIRM_WAIT` | 20 | Seconds before confirming a status change |

| `recon_extra.sh` | Default | Meaning |
|---|---|---|
| `PASSIVE` | 0 | Disables `ep`, and `alterx` unless `ALTERX_ALLOW=1` |
| `ALTERX_LIMIT` / `ALTERX_RL` | 50000 / 100 | Permutations per root / DNS rate |
| `FORCE` | 0 | Ignore the alterx weekly limit |
| `GAU_BATCH` | 15 | Hosts per gau run |
| `GAU_SCAN_EXISTING` | 0 | Also scan already known hosts |
| `EP_PARALLEL` / `EP_DELAY` | 4 / 0.3 | Parallel JS downloads / delay between pages |
| `EP_MAX_JS` | 60 | JS files per page |
| `EP_JS_DAYS` | 21 | JS archive retention |
| `EP_HEADER` / `EP_UA` | empty / Firefox | Custom header / User-Agent |

`PASSIVE` applies to `recon_extra.sh` only. `recon.sh` always probes hosts with `httpx`.

## Security notes

- Never commit `.env`, scope files or scan results. The included `.gitignore` covers the default names.
- `extra/secrets_known.txt` stores found secrets in plain text, and truncated values are sent to Telegram. Protect the folder and check whether the program allows this.
- Secret scan hits are leads, not findings. Verify them within the program rules.

## Upgrading from the Turkish version

Stop cron, back up the folder, copy the new scripts in, then run `bash migrate.sh` once. Update your crontab: `recon_ek.sh` is now `recon_extra.sh`, and `hepsi` is now `all`.
