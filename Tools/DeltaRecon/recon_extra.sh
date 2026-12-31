#!/bin/bash
# =====================================================================
#  DELTARECON EXTRA  (companion script for recon.sh)
#
#  Usage:  recon_extra.sh ct       -> crt.sh certificate monitoring (catches new names early)
#          recon_extra.sh gau      -> collects URLs from web archives for new/active hosts (passive)
#          recon_extra.sh alterx   -> permutation-based hidden subdomain discovery (weekly)
#          recon_extra.sh ep       -> watches endpoint/JS changes on chosen pages (low-rate requests to the target)
#          recon_extra.sh all      -> runs ct, gau, alterx, ep in order
#
#  Shares the folder, .env, scope.txt and domain_db.tsv with recon.sh.
# =====================================================================
# Data folder: the folder this script lives in, unless DELTARECON_DIR is set
DIR="${DELTARECON_DIR:-$(dirname "$(readlink -f "$0")")}"
cd "$DIR" || exit 1

export PATH=$PATH:/usr/local/go/bin:$HOME/go/bin:/usr/local/bin:/usr/bin:/bin
export LC_ALL=C.UTF-8

MOD="${1:-}"
case "$MOD" in ct|gau|alterx|ep|all) ;; *) echo "Usage: $0 {ct|gau|alterx|ep|all}  (secret scanning runs automatically as part of ep)"; exit 1 ;; esac

# ------------------------- SETTINGS ----------------------------------
SCOPE="scope.txt"
OOS="out_of_scope.txt"
ENV_FILE="$DIR/.env"
DB="domain_db.tsv"                 # recon.sh database (read only)

CT_WAIT=${CT_WAIT:-30}             # Delay between retries when crt.sh fails (seconds)
CT_MAX_LINES=40                    # Max new CT names listed in one Telegram message

GAU_BATCH=15                       # Max hosts processed by gau per run
GAU_MAX_LINES=10                   # Max interesting URLs per host in the message
GAU_SCAN_EXISTING=${GAU_SCAN_EXISTING:-0}   # 1 = on first run, also scan hosts already in the database (in batches)

ALTERX_LIMIT=${ALTERX_LIMIT:-50000}   # Max permutations resolved per root domain
ALTERX_RL=${ALTERX_RL:-100}           # DNS query rate (queries/s)
ALTERX_MIN_SEEDS=5                    # Minimum known hosts needed for a root domain
ALTERX_DAYS=6                         # Minimum days between two alterx runs
ALTERX_MAX_LINES=40
EP_DELAY=${EP_DELAY:-0.3}          # Delay between pages (seconds)
EP_PARALLEL=${EP_PARALLEL:-4}      # JS files fetched at once (lower it if the program has a rate limit, 1 = sequential)
EP_MAX_JS=${EP_MAX_JS:-60}         # Max JS files per page (in page order)
EP_MAX_LINES=15                    # Max new endpoints per host in the message
EP_JS_DAYS=${EP_JS_DAYS:-21}       # How many days to keep the JS archive (older files are deleted)
EP_JS_MAX_LINES=12                 # Max interesting lines shown in a JS diff message
EP_HEADER="${EP_HEADER:-}"         # Custom header if the program requires it, e.g. EP_HEADER='X-Bug-Bounty: yourname'
EP_UA="${EP_UA:-Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0}"
EP_PRIORITY='(admin|internal|debug|graphql|swagger|openapi|api-docs|actuator|config|export|upload|backup|token|oauth|auth|webhook|callback|private|staging|secret|password|reset|invoice|billing|payment|impersonate|sudo|v[0-9]+/)'
PASSIVE=${PASSIVE:-0}              # 1 = ep (direct HTTP to the target) is off, alterx is off unless allowed
ALTERX_ALLOW=${ALTERX_ALLOW:-0}    # 1 = run alterx (heavy DNS querying) even in PASSIVE mode
FORCE=${FORCE:-0}                  # 1 = alterx ignores the day check

PRIORITY_REGEX='(^|[.-])(admin|administrator|dev|develop|staging|stage|stg|test|testing|uat|qa|internal|intranet|jenkins|gitlab|git|vpn|beta|sandbox|panel|backup|old|debug|grafana|kibana|jira|sso|login|api)[0-9]*([.-]|$)'

# URL patterns considered "interesting" in gau output
GAU_INTERESTING='(/(admin|administrator|dashboard|console|manage|internal|debug|staging|backup|dump|config|swagger|openapi|graphql|api-docs|actuator|phpinfo|[.]env|[.]git|[.]svn|wp-config|id_rsa|credentials|secret)([/?.]|$)|[.](sql|bak|old|zip|tar|gz|7z|rar|log|conf|cfg|ini|yml|yaml|pem|key|p12|pfx|db|sqlite|env)([?]|$)|[?&](url|redirect|redirect_uri|redirect_url|return|returnurl|return_url|next|dest|destination|continue|callback|file|path|template|include|load|src|domain|host|target|uri|cmd|exec|token|apikey|api_key)=)'
GAU_EXT_BLACKLIST="png,jpg,jpeg,gif,svg,ico,css,woff,woff2,ttf,eot,mp4,mp3,webp"

# ------------------------- FILES -------------------------------------
E="$DIR/extra"; mkdir -p "$E" "$E/gau"
CT_KNOWN="$E/ct_known.txt"
CT_BASE="$E/ct_baseline_roots.txt"
GAU_DONE="$E/gau_done.txt"
ALTERX_KNOWN="$E/alterx_known.txt"
EP_HOSTS_KNOWN="$E/ep_hosts_known.txt"
TG_LOG="$DIR/telegram_debug.log"
touch "$CT_KNOWN" "$CT_BASE" "$ALTERX_KNOWN" "$EP_HOSTS_KNOWN"
[ -f "$DB" ] || : > "$DB"

if [ -f "$ENV_FILE" ]; then set -a; source "$ENV_FILE"; set +a; fi
if [ -z "$TELEGRAM_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo "[-] TELEGRAM_TOKEN / TELEGRAM_CHAT_ID is not set (check .env)."; exit 1
fi
[ -s "$SCOPE" ] || { echo "[-] $SCOPE is empty or missing."; exit 1; }

# ------------------------- LOCK (per module) -------------------------
LOCKFILE="/tmp/deltarecon_extra_$(basename "$DIR")_${MOD}.lock"
if [ -f "$LOCKFILE" ]; then
    PID=$(cat "$LOCKFILE")
    if ps -p "$PID" > /dev/null 2>&1; then
        echo "[-] extra/$MOD is still running, skipping."; exit 0
    fi
    rm -f "$LOCKFILE"
fi
echo $$ > "$LOCKFILE"
trap 'rm -f "$LOCKFILE"' EXIT

# ------------------------- HELPERS -----------------------------------
_tg_post() {
    local resp
    resp=$(curl -s --max-time 20 -X POST "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "disable_web_page_preview=true" \
        --data-urlencode "text=${TARGET_NAME:+[$TARGET_NAME] }$1")
    echo "$(date '+%F %T') - [extra/$MOD] $resp" >> "$TG_LOG"
    sleep 1
}
send_tg() {
    local text="$1" chunk="" line
    [ -z "$text" ] && return 0
    while IFS= read -r line; do
        line="${line:0:1000}"
        if [ $(( ${#chunk} + ${#line} + 1 )) -gt 3900 ]; then _tg_post "$chunk"; chunk=""; fi
        chunk+="$line"$'\n'
    done <<< "$text"
    [ -n "$chunk" ] && _tg_post "$chunk"
    return 0
}

# reads stdin, drops anything listed in out_of_scope.txt
oos_filter() {
    if [ -s "$OOS" ]; then grep -v -F -f "$OOS" || true; else cat; fi
}

sed 's/^\*\.//; s/\r$//; s/^[ \t]*//; s/[ \t]*$//' "$SCOPE" | grep -v '^$' | sort -u > "$E/scope_clean.txt"
cut -f1 "$DB" | sort -u > "$E/db_hosts.txt"

# =====================================================================
#  1) CT MONITORING (crt.sh)
# =====================================================================
ct_mode() {
    command -v jq >/dev/null 2>&1   || { echo "[-] jq missing (sudo apt install jq)"; return 1; }
    command -v dnsx >/dev/null 2>&1 || { echo "[-] dnsx missing"; return 1; }

    : > "$E/ct_candidates.txt"
    local ok=0 fail=0 new_base=0 root re fetch_ok attempt code crc
    while read -r root <&3; do
        [ -z "$root" ] && continue
        re="${root//./\\.}"
        # crt.sh often returns temporary 502s: try 3 times
        fetch_ok=0
        for attempt in 1 2 3; do
            code=$(curl -sS --max-time 180 "https://crt.sh/?q=%25.${root}&output=json&exclude=expired" -o "$E/ct_raw.json" -w '%{http_code}' </dev/null 2>"$E/ct_curl_error.txt"); crc=$?
            if [ "$crc" = 0 ] && jq -e 'type=="array"' "$E/ct_raw.json" >/dev/null 2>&1; then fetch_ok=1; break; fi
            echo "[-] $root: crt.sh error, attempt $attempt/3 (curl=$crc http=${code:-none}) $(head -c 150 "$E/ct_curl_error.txt" | tr '\n' ' ')$( [ "$crc" = 0 ] && echo ' | response: '$(head -c 60 "$E/ct_raw.json" | tr '\n' ' ') )"
            [ "$attempt" -lt 3 ] && sleep "$CT_WAIT"
        done
        if [ "$fetch_ok" = 1 ]; then
            jq -r '.[].name_value' "$E/ct_raw.json" | tr 'A-Z' 'a-z' \
              | grep -E '^[a-z0-9._-]+$' | grep -E "(^|\.)${re}$" | sort -u | oos_filter > "$E/ct_cur.txt"
            ok=$((ok+1))
            if grep -qxF "$root" "$CT_BASE"; then
                cat "$E/ct_cur.txt" >> "$E/ct_candidates.txt"
            else
                # first successful fetch for this root: silent baseline
                cat "$E/ct_cur.txt" >> "$CT_KNOWN"; echo "$root" >> "$CT_BASE"; new_base=$((new_base+1))
            fi
        else
            fail=$((fail+1))
        fi
    done 3< "$E/scope_clean.txt"

    # crt.sh goes down now and then; after 6 runs in a row with no answer, warn once
    if [ "$ok" = 0 ]; then
        local n=$(( $(cat "$E/.ct_errors" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$E/.ct_errors"
        [ "$n" = 6 ] && send_tg "⚠️ crt.sh has not answered 6 times in a row, CT monitoring is currently not working."
        echo "[-] crt.sh did not answer ($n)."; return 0
    fi
    echo 0 > "$E/.ct_errors"

    if [ "$new_base" -gt 0 ]; then
        send_tg "🔐 CT monitoring started (baseline taken for $new_base root domains, existing certificate names were not reported)."
    fi

    sort -u "$E/ct_candidates.txt" > "$E/ct_candidates_s.txt"
    cat "$CT_KNOWN" "$E/db_hosts.txt" | sort -u > "$E/ct_known_all.txt"
    grep -F -x -v -f "$E/ct_known_all.txt" "$E/ct_candidates_s.txt" > "$E/ct_new.txt" || true
    [ -s "$E/ct_new.txt" ] || { echo "[+] CT: no new names."; return 0; }

    cat "$E/ct_new.txt" >> "$CT_KNOWN"
    local now; now=$(date +'%F %T')
    sed "s/^/$now  /" "$E/ct_new.txt" >> "$E/ct_new_log.txt"

    dnsx -l "$E/ct_new.txt" -silent -nc -retry 2 -t 25 2>/dev/null | sort -u > "$E/ct_resolved.txt"

    { grep -E "$PRIORITY_REGEX" "$E/ct_new.txt"; grep -v -E "$PRIORITY_REGEX" "$E/ct_new.txt"; } > "$E/ct_sorted.txt"
    local total; total=$(wc -l < "$E/ct_new.txt")
    local list
    list=$(awk -v re="$PRIORITY_REGEX" -v max="$CT_MAX_LINES" '
        FILENAME==ARGV[1] { c[$1]=1; next }
        { n++; if (n<=max) print "  " (($0 ~ re) ? "🔥" : "•") " " $0 "  " (($0 in c) ? "[resolves]" : "[not resolving yet]") }
        END { if (n>max) print "  … +" (n-max) " more (extra/ct_new_log.txt)" }
    ' "$E/ct_resolved.txt" "$E/ct_sorted.txt")

    send_tg "🔐 CT: ${total} new certificate names
(subfinder may not have seen these yet)

${list}"
    echo "[+] CT: reported $total new names."
}

# =====================================================================
#  2) GAU (URL collection from archives, passive)
# =====================================================================
gau_mode() {
    command -v gau >/dev/null 2>&1 || { echo "[-] gau missing (go install github.com/lc/gau/v2/cmd/gau@latest)"; return 1; }

    # active hosts that answer over HTTP
    if [ "$PASSIVE" = 1 ]; then   # status codes may be unknown in PASSIVE mode, take all active hosts
        awk -F'\t' '$4=="active" {print $1}' "$DB" | sort -u | oos_filter > "$E/gau_targets.txt"
    else
        awk -F'\t' '$4=="active" && $3!="-" {print $1}' "$DB" | sort -u | oos_filter > "$E/gau_targets.txt"
    fi
    [ -s "$E/gau_targets.txt" ] || { echo "[-] no targets for gau."; return 0; }

    if [ ! -f "$GAU_DONE" ]; then
        if [ "$GAU_SCAN_EXISTING" = 1 ]; then
            : > "$GAU_DONE"
        else
            cp "$E/gau_targets.txt" "$GAU_DONE"
            send_tg "📜 GAU ready: $(wc -l < "$GAU_DONE") existing hosts marked as baseline. Only NEW hosts will be scanned from now on. (To scan existing ones too: delete extra/gau_done.txt, then run GAU_SCAN_EXISTING=1 bash recon_extra.sh gau.)"
            return 0
        fi
    fi

    grep -F -x -v -f "$GAU_DONE" "$E/gau_targets.txt" > "$E/gau_queue.txt" || true
    [ -s "$E/gau_queue.txt" ] || { echo "[+] GAU: no hosts in queue."; return 0; }
    local queued; queued=$(wc -l < "$E/gau_queue.txt")
    head -n "$GAU_BATCH" "$E/gau_queue.txt" > "$E/gau_batch.txt"

    local MSG="" host out rc total m lines done_count=0
    while read -r host <&3; do
        [ -z "$host" ] && continue
        out="$E/gau/${host}.txt"
        echo "[+] gau ($((done_count+1))/$(wc -l < "$E/gau_batch.txt")): $host  $(date +%H:%M:%S)"
        timeout 5m gau --threads 2 --timeout 20 --retries 1 --blacklist "$GAU_EXT_BLACKLIST" "$host" </dev/null 2>/dev/null \
            | head -n 200000 | sort -u > "$out"
        rc=${PIPESTATUS[0]}
        # on timeout, do not mark as done so it is retried next run
        if [ "$rc" = 124 ]; then echo "[-] gau timed out: $host"; continue; fi
        echo "$host" >> "$GAU_DONE"; done_count=$((done_count+1))

        total=$(wc -l < "$out")
        m=$(grep -Eaic "$GAU_INTERESTING" "$out")
        if [ "${m:-0}" -gt 0 ]; then
            lines=$(grep -Eai "$GAU_INTERESTING" "$out" | head -n "$GAU_MAX_LINES" | cut -c1-160 | sed 's/^/   /')
            MSG+="📜 ${host}  (${total} URLs, ${m} interesting)"$'\n'"${lines}"$'\n\n'
        fi
    done 3< "$E/gau_batch.txt"

    local left=$(( queued - done_count ))
    if [ -n "$MSG" ]; then
        send_tg "📜 GAU FINDINGS (from archives, no requests sent to the target)

${MSG}All URLs: extra/gau/<host>.txt$( [ "$left" -gt 0 ] && echo " | $left hosts still queued")"
    fi
    echo "[+] GAU: processed $done_count hosts, $left queued."
}

# =====================================================================
#  3) ALTERX (permutations, weekly)
# =====================================================================
alterx_mode() {
    if [ "$PASSIVE" = 1 ] && [ "$ALTERX_ALLOW" != 1 ]; then
        echo "[-] alterx: skipped in PASSIVE mode (heavy DNS querying). Add ALTERX_ALLOW=1 to .env to run it."; return 0
    fi
    local t tools="alterx dnsx"; [ "$PASSIVE" != 1 ] && tools="$tools httpx"
    for t in $tools; do
        command -v "$t" >/dev/null 2>&1 || { echo "[-] $t missing"; return 1; }
    done

    local now last; now=$(date +%s); last=$(cat "$E/.last_alterx" 2>/dev/null || echo 0)
    if [ $((now - last)) -lt $((ALTERX_DAYS * 86400)) ] && [ "$FORCE" != 1 ]; then
        echo "[+] alterx: less than $ALTERX_DAYS days since the last run, skipping."; return 0
    fi

    cat "$E/db_hosts.txt" "$ALTERX_KNOWN" "$CT_KNOWN" | sort -u > "$E/alterx_known_all.txt"
    : > "$E/alterx_raw.txt"
    local WILD="" root re rnd count

    while read -r root <&3; do
        [ -z "$root" ] && continue
        re="${root//./\\.}"
        cat "$E/db_hosts.txt" "$CT_KNOWN" | grep -E "(^|\.)${re}$" | sort -u > "$E/alterx_seeds.txt"
        count=$(wc -l < "$E/alterx_seeds.txt")
        if [ "$count" -lt "$ALTERX_MIN_SEEDS" ]; then echo "[-] $root: not enough seeds ($count)"; continue; fi

        # permutations are pointless with wildcard DNS (everything resolves)
        rnd="zz$(date +%s)${RANDOM}.${root}"
        if echo "$rnd" | dnsx -silent -nc -retry 2 2>/dev/null | grep -q .; then
            echo "[!] $root: wildcard DNS, skipped"; WILD+="$root "; continue
        fi

        echo "[+] alterx: resolving up to $ALTERX_LIMIT names for $root ($count seeds, ${ALTERX_RL}/s)..."
        # Resolved names are written immediately: follow progress with 'wc -l extra/alterx_raw.txt'
        alterx -l "$E/alterx_seeds.txt" -enrich -limit "$ALTERX_LIMIT" -silent -duc </dev/null 2>/dev/null \
          | grep -F -x -v -f "$E/alterx_known_all.txt" \
          | timeout 60m dnsx -silent -nc -retry 2 -t 25 -rl "$ALTERX_RL" -r 1.1.1.1,8.8.8.8,9.9.9.9 2>/dev/null \
          >> "$E/alterx_raw.txt"
        echo "[+] alterx: $root done, $(wc -l < "$E/alterx_raw.txt") resolved names so far."
    done 3< "$E/scope_clean.txt"

    # More than 20 names under one parent usually means that parent is a wildcard, drop them
    awk '{p=$0; sub(/^[^.]+\./,"",p); c[p]++; l[NR]=$0; pp[NR]=p}
         END{for(i=1;i<=NR;i++) if (c[pp[i]]<=20) print l[i]}' "$E/alterx_raw.txt" \
      | sort -u | oos_filter > "$E/alterx_clean.txt"
    grep -F -x -v -f "$E/alterx_known_all.txt" "$E/alterx_clean.txt" > "$E/alterx_new.txt" || true
    echo "$now" > "$E/.last_alterx"

    if [ ! -s "$E/alterx_new.txt" ]; then
        echo "[+] alterx: no new names."
        [ -n "$WILD" ] && send_tg "🧬 ALTERX: no new names. Skipped because of wildcard DNS: $WILD"
        return 0
    fi
    cat "$E/alterx_new.txt" >> "$ALTERX_KNOWN"

    : > "$E/alterx_details.tsv"
    if [ "$PASSIVE" != 1 ]; then
    httpx -l "$E/alterx_new.txt" -threads 10 -rl 5 -timeout 7 -retries 1 \
          -title -tech-detect -status-code -silent -nc 2>/dev/null \
      | awk '{u=$1; sub(/^https?:\/\//,"",u); sub(/[:\/].*$/,"",u); sub(/^[^ ]+ ?/,""); if (u!="") print u"\t"$0}' \
      | sort -u -k1,1 > "$E/alterx_details.tsv"
    fi

    local total list
    total=$(wc -l < "$E/alterx_new.txt")
    { grep -E "$PRIORITY_REGEX" "$E/alterx_new.txt"; grep -v -E "$PRIORITY_REGEX" "$E/alterx_new.txt"; } > "$E/alterx_sorted.txt"
    list=$(awk -F'\t' -v re="$PRIORITY_REGEX" -v max="$ALTERX_MAX_LINES" '
        FILENAME==ARGV[1] { z[$1]=$2; next }
        { n++; if (n<=max) { print "  " (($1 ~ re) ? "🔥" : "•") " " $1; if ($1 in z) print "      ↳ " z[$1] } }
        END { if (n>max) print "  … +" (n-max) " more (extra/alterx_new.txt)" }
    ' "$E/alterx_details.tsv" "$E/alterx_sorted.txt")

    send_tg "🧬 ALTERX: ${total} new names (found by permutation, not in the subfinder/CT lists)$( [ -n "$WILD" ] && echo $'\n'"(skipped because of wildcard: $WILD)" )

${list}"
    echo "[+] alterx: reported $total new names."
}

# =====================================================================
#  4) ENDPOINT TRACKING (ep)  -- sends DIRECT but low-rate requests to the target
#     Fetches the HTML + JS of the pages in extra/watch_hosts.txt, extracts paths,
#     compares with the previous run and reports only NEW ones.
# =====================================================================
url_host() { sed -E 's|^[a-zA-Z]+://||; s|[/:?#].*$||' <<<"$1" | tr 'A-Z' 'a-z'; }

host_in_scope() {
    local h="$1"
    grep -qE "$EP_HOST_RE" <<<"$h" || return 1
    if [ -s "$OOS" ] && grep -qF -f "$OOS" <<<"$h"; then return 1; fi
    return 0
}

abs_url() {   # $1=base (curl's final URL)  $2=relative or absolute address
    local base="$1" rel="$2" origin dir
    origin=$(sed -E 's|^([a-zA-Z]+://[^/]+).*|\1|' <<<"$base")
    dir="${base%%[?#]*}"
    case "$dir" in *://*/*) dir="${dir%/*}/" ;; *) dir="$dir/" ;; esac
    case "$rel" in
        http://*|https://*) echo "$rel" ;;
        //*) echo "https:${rel}" ;;
        /*)  echo "${origin}${rel}" ;;
        *)   echo "${dir}${rel#./}" ;;
    esac
}

# ep_fetch URL FILE -> writes to FILE, prints the final (post-redirect) URL
ep_fetch() {
    local HDR=()
    [ -n "$EP_HEADER" ] && HDR=(-H "$EP_HEADER")
    curl -sS -L --max-redirs 3 --max-time 25 --max-filesize 3000000 -A "$EP_UA" "${HDR[@]}" \
         -w '%{url_effective}' -o "$2" "$1" </dev/null 2>/dev/null
}

# ep_extract FILE -> prints the endpoints in the file (paths + in-scope absolute URLs)
ep_extract() {
    local Q=$'["\'`]'
    {
        grep -ohE "${Q}/[A-Za-z0-9_./{}:@%?=&~+*-]{2,200}${Q}" "$1" | sed -E "s/^${Q}//; s/${Q}\$//"
        grep -ohE "https?://[A-Za-z0-9._-]+(:[0-9]+)?(/[A-Za-z0-9_./{}:@%?=&~+-]*)?" "$1" | sort -u \
          | while read -r u; do host_in_scope "$(url_host "$u")" && echo "$u"; done
    } | grep -vE '^//' \
      | grep -vE '\.(png|jpe?g|gif|svg|ico|css|woff2?|ttf|eot|otf|mp4|webp|map|js)([?].*)?$' \
      | grep -vE '^/cdn-cgi/|__cf_chl|challenge-platform' | grep -vE '^https?://[^/?#]+/?$' \
      | sed -E 's/[?&](_gl|_ga|gclid|fbclid|msclkid|mc_cid|mc_eid|utm_[a-z_]+)(=[^&]*)?//g; s/^([^?]*)&/\1?/; s/[?&]$//' \
      | grep -E '[A-Za-z]{2,}' | sort -u
}

ep_mode() {
    if [ "$PASSIVE" = 1 ]; then echo "[-] ep: skipped in PASSIVE mode (sends HTTP requests directly to the target)."; return 0; fi
    command -v curl >/dev/null 2>&1 || { echo "[-] curl missing"; return 1; }
    local WATCH="${EP_WATCH:-$E/watch_hosts.txt}" today; today=$(date +%F)
    mkdir -p "$E/ep"

    if [ ! -f "$WATCH" ]; then
        cat > "$WATCH" <<'EOT'
# Pages whose endpoint/JS changes you want to watch.
# One host or full URL per line. Lines starting with '#' are comments.
# Examples:
# app.example.com
# https://www.example.com/dashboard
EOT
        echo "[-] Created $WATCH. Add the hosts/URLs you want to watch, then run again."
        return 0
    fi

    grep -v '^[[:space:]]*#' "$WATCH" | sed 's/\r$//; s/^[ \t]*//; s/[ \t]*$//' | grep -v '^$' | sort -u > "$E/ep_targets.txt"
    [ -s "$E/ep_targets.txt" ] || { echo "[-] watch list is empty: $WATCH"; return 0; }

    local ROOT_ALT; ROOT_ALT=$(sed 's/\./\\./g' "$E/scope_clean.txt" | paste -sd'|')
    EP_HOST_RE="(^|[.])(${ROOT_ALT})\$"

    cat "$E/db_hosts.txt" "$CT_KNOWN" "$ALTERX_KNOWN" "$EP_HOSTS_KNOWN" | sort -u > "$E/ep_known_hosts.txt"

    : > "$E/ep_eff_this_run.txt"
    rm -rf "$E/ep_grp"; mkdir -p "$E/ep_grp"
    local MSG="" HMSG="" base=0 processed=0 errors=0 target url key host eff fhost rc st rel j jh f grp
    while read -r target <&3; do
        [ -z "$target" ] && continue
        case "$target" in http://*|https://*) url="$target" ;; *) url="https://${target}/" ;; esac
        host=$(url_host "$url")
        if ! host_in_scope "$host"; then echo "[-] out of scope, skipped: $host"; continue; fi
        local page="$E/ep_page.tmp" all="$E/ep_all.tmp"

        echo "[+] ep: $url"
        eff=$(ep_fetch "$url" "$page"); rc=$?
        if [ "$rc" -ne 0 ] || [ ! -s "$page" ]; then echo "[-] could not fetch $url (curl=$rc)"; errors=$((errors+1)); continue; fi
        fhost=$(url_host "$eff")
        if ! host_in_scope "$fhost"; then echo "[-] $url redirected out of scope ($fhost), skipped"; continue; fi
        if grep -qxF "$eff" "$E/ep_eff_this_run.txt"; then echo "[-] $url -> $eff already processed in this run (same redirect target), skipped"; continue; fi
        echo "$eff" >> "$E/ep_eff_this_run.txt"
        key=$(echo "$eff" | sed -E 's|^https?://||; s|[^A-Za-z0-9._-]|_|g')   # state is tied to the page's real address
        [ "$fhost" != "$host" ] && echo "    (redirect: $host -> $fhost)"
        if head -c 60000 "$page" | grep -qE '_cf_chl_opt|challenge-platform|cf-browser-verification|__cf_chl' \
           || head -c 30000 "$page" | grep -qiE '<title>[^<]*(just a moment|attention required|access denied|403 forbidden)'; then
            echo "[-] $url returned a bot protection/block page, skipped this run"; errors=$((errors+1)); continue
        fi

        cat "$page" > "$all"; echo >> "$all"
        grep -oiE "(src|href)=[\"'][^\"']+[\"']" "$page" | sed -E "s/^[a-zA-Z]+=[\"']//; s/[\"']\$//" \
          | grep -iE '\.m?js([?#].*)?$' | awk '!s[$0]++' > "$E/ep_jsrel.txt"
        : > "$E/ep_js.txt"
        while read -r rel <&4; do
            [ -z "$rel" ] && continue
            j=$(abs_url "$eff" "$rel"); jh=$(url_host "$j")
            host_in_scope "$jh" && echo "$j" >> "$E/ep_js.txt"
        done 4< "$E/ep_jsrel.txt"
        # keep page order (alphabetical sorting would pick different hashed files on every deploy)
        awk '!s[$0]++' "$E/ep_js.txt" > "$E/ep_js_full.txt"
        head -n "$EP_MAX_JS" "$E/ep_js_full.txt" > "$E/ep_js2.txt"
        if [ "$(wc -l < "$E/ep_js_full.txt")" -gt "$EP_MAX_JS" ]; then
            echo "    [!] found $(wc -l < "$E/ep_js_full.txt") JS files, fetching only the first $EP_MAX_JS (raise EP_MAX_JS to change)"
        fi
        echo "    fetching $(wc -l < "$E/ep_js2.txt") JS files (max $EP_PARALLEL at once)..."
        rm -f "$E"/ep_jsdl_*.tmp
        local i=0 running=0
        while read -r j <&4; do
            i=$((i+1))
            ( ep_fetch "$j" "$E/ep_jsdl_${i}.tmp" >/dev/null 2>&1 || rm -f "$E/ep_jsdl_${i}.tmp" ) &
            running=$((running+1))
            if [ "$running" -ge "$EP_PARALLEL" ]; then wait -n; running=$((running-1)); fi
        done 4< "$E/ep_js2.txt"
        wait
        : > "$E/ep_jsblob.tmp"
        for f in "$E"/ep_jsdl_*.tmp; do
            [ -f "$f" ] && { cat "$f" >> "$all"; echo >> "$all"; cat "$f" >> "$E/ep_jsblob.tmp"; echo >> "$E/ep_jsblob.tmp"; }
        done
        rm -f "$E"/ep_jsdl_*.tmp

        ep_extract "$all" > "$E/ep_cur.txt"
        if [ ! -s "$E/ep_cur.txt" ]; then echo "[-] $url: no endpoints extracted, skipped"; continue; fi
        processed=$((processed+1))
        secret_scan "$all" "$host"
        [ -s "$E/ep_jsblob.tmp" ] && js_diff_scan "$E/ep_jsblob.tmp" "$key" "$host"

        # --- unknown in-scope hosts mentioned in JS/HTML ---
        grep -ohiE "[a-z0-9][a-z0-9._-]*\.(${ROOT_ALT})" "$all" | tr 'A-Z' 'a-z' | grep -vE "^(${ROOT_ALT})$" | sort -u > "$E/ep_hosts_cur.txt"
        printf '%s\n%s\n' "$host" "$fhost" >> "$E/ep_known_hosts.txt"   # a watched host itself is never "new"
        grep -F -x -v -f "$E/ep_known_hosts.txt" "$E/ep_hosts_cur.txt" | oos_filter > "$E/ep_new_hosts.txt" || true
        if [ -s "$E/ep_new_hosts.txt" ]; then
            HMSG+="🆕 Unlisted hosts referenced on ${host}:"$'\n'"$(sed 's/^/   • /' "$E/ep_new_hosts.txt")"$'\n\n'
            cat "$E/ep_new_hosts.txt" >> "$EP_HOSTS_KNOWN"; cat "$E/ep_new_hosts.txt" >> "$E/ep_known_hosts.txt"
        fi

        # --- endpoint comparison ---
        st="$E/ep/${key}.tsv"
        if [ ! -f "$st" ]; then
            awk -v d="$today" '{print $0"\t"d}' "$E/ep_cur.txt" > "$st"; base=$((base+1))
        else
            cut -f1 "$st" | sort -u > "$E/ep_old.txt"
            grep -F -x -v -f "$E/ep_old.txt" "$E/ep_cur.txt" > "$E/ep_new.txt" || true
            if [ -s "$E/ep_new.txt" ]; then
                awk -v d="$today" '{print $0"\t"d}' "$E/ep_new.txt" >> "$st"
                # Hosts sharing infrastructure (same set of new endpoints) are grouped into one message
                grp=$(sort "$E/ep_new.txt" | md5sum | cut -c1-12)
                echo "$host" >> "$E/ep_grp/$grp.hosts"
                if [ ! -f "$E/ep_grp/$grp.n" ]; then
                    wc -l < "$E/ep_new.txt" > "$E/ep_grp/$grp.n"
                    echo "$key" > "$E/ep_grp/$grp.key"
                    { grep -E "$EP_PRIORITY" "$E/ep_new.txt"; grep -v -E "$EP_PRIORITY" "$E/ep_new.txt"; } \
                        | head -n "$EP_MAX_LINES" | awk -v re="$EP_PRIORITY" '{print "   " (($0 ~ re) ? "🔥" : "•") " " $0}' > "$E/ep_grp/$grp.txt"
                fi
            fi
        fi
        sleep "$EP_DELAY"
    done 3< "$E/ep_targets.txt"

    local gf hosts gn
    for gf in "$E"/ep_grp/*.hosts; do
        [ -f "$gf" ] || continue
        grp=$(basename "$gf" .hosts)
        hosts=$(sort -u "$gf" | paste -sd, | sed 's/,/, /g')
        gn=$(cat "$E/ep_grp/$grp.n")
        MSG+="🔎 ${hosts} — ${gn} new endpoints"$'\n'"$(cat "$E/ep_grp/$grp.txt")"$'\n'
        [ "$gn" -gt "$EP_MAX_LINES" ] && MSG+="   … +$((gn-EP_MAX_LINES)) more (extra/ep/$(cat "$E/ep_grp/$grp.key").tsv)"$'\n'
        MSG+=$'\n'
    done

    js_archive_cleanup
    [ "$base" -gt 0 ] && send_tg "🔎 Endpoint tracking: baseline taken for ${base} pages (existing endpoints were not reported). Only new ones will be sent from now on."
    if [ -n "$MSG$HMSG" ]; then
        send_tg "🔎 ENDPOINT / JS CHANGES

${MSG}${HMSG}"
    fi
    echo "[+] ep: processed $processed pages, $errors errors/skipped."
}

# =====================================================================
#  5) DAILY JS ARCHIVE + DIFF  (stores each host's JS per day, reports changed code)
#     File names can change on every deploy (e.g. Next.js hashes), so ALL JS of a host
#     is merged into one blob and the blobs are compared; code changes (added/removed
#     lines) are visible even when file names change.
# =====================================================================
js_diff_scan() {   # $1 = JS content downloaded this run (no HTML)  $2 = key (folder name)  $3 = host label
    local blob="$1" key="$2" label="$3" dir="$E/js_history/$key" today; today=$(date +%F)
    mkdir -p "$dir"
    local today_file="$dir/$today.js"

    # Already have a snapshot for today (second ep run)? One diff report per day is enough.
    if [ -f "$today_file" ]; then
        cp "$blob" "$today_file"   # refresh the content but do not report again
        return 0
    fi
    cp "$blob" "$today_file"

    # Find the latest snapshot before today
    local prev; prev=$(ls "$dir" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}\.js$' | sort | grep -B1 "^${today}\.js$" | head -n1)
    if [ -z "$prev" ] || [ "$prev" = "$today.js" ]; then
        return 0   # first day for this host, nothing to compare with
    fi

    local added removed add_n rem_n
    added=$(diff -u "$dir/$prev" "$today_file" 2>/dev/null | grep -E '^\+[^+]' | sed 's/^\+//')
    removed=$(diff -u "$dir/$prev" "$today_file" 2>/dev/null | grep -E '^-[^-]' | sed 's/^-//')
    add_n=$(grep -c . <<<"$added" 2>/dev/null); add_n=${add_n:-0}
    rem_n=$(grep -c . <<<"$removed" 2>/dev/null); rem_n=${rem_n:-0}
    [ "$add_n" = 0 ] && [ "$rem_n" = 0 ] && return 0   # no difference

    # Highlight added lines that look like code (calls, new functions, endpoints, routes)
    local interesting
    interesting=$(grep -E 'fetch\(|axios\.|XMLHttpRequest|\.post\(|\.get\(|\.put\(|\.delete\(|["'"'"']\/api\/|["'"'"']\/graphql|function[ (]|=>|class [A-Za-z]' <<<"$added" \
              | sed -E 's/^[[:space:]]+//' | cut -c1-120 | awk '!s[$0]++' | head -n "$EP_JS_MAX_LINES")

    local message="📜 ${label}: JS code changed (${prev} → ${today})  +${add_n} / -${rem_n} lines"
    if [ -n "$interesting" ]; then
        message+=$'\n'"$(sed 's/^/   • /' <<<"$interesting")"
    fi
    send_tg "$message"
}

# Delete JS archive files older than EP_JS_DAYS (keeps disk usage down)
js_archive_cleanup() {
    find "$E/js_history" -maxdepth 2 -name '*.js' -mtime +"$EP_JS_DAYS" -delete 2>/dev/null || true
}

# =====================================================================
#  6) SECRET SCAN (part of ep, per host)
#     Tries to drop obvious noise (placeholders, sample values). Some hits are public
#     client keys by design, so ALWAYS verify manually and never auto-report.
# =====================================================================
SECRETS_KNOWN="$E/secrets_known.txt"; touch "$SECRETS_KNOWN"
SECRET_REGEX='(AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|sk_live_[0-9a-zA-Z]{24}|rk_live_[0-9a-zA-Z]{24}|xox[baprs]-[0-9a-zA-Z-]{10,48}|gh[pousr]_[0-9a-zA-Z_]{36}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|-----BEGIN (RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----|mongodb(\+srv)?://[^[:space:]"'"'"']+|postgres(ql)?://[^[:space:]"'"'"']+)'
# Obvious harmless/placeholder values. Note: Firebase/Maps keys ("AIza...") are often public on
# purpose; they are NOT filtered here, so check their restrictions before treating them as a finding.
SECRET_IGNORE='(XXXXXXXX|000000000000|example\.com|00000000-0000|YOUR[_-]?API[_-]?KEY|INSERT[_-]?KEY|changeme|dummy|placeholder|test_?key|fake)'

secret_scan() {   # $1 = file to scan  $2 = host label (shown in the message)
    local f="$1" label="$2" found fresh
    [ -s "$f" ] || return 0
    found=$(grep -ohE -e "$SECRET_REGEX" "$f" 2>/dev/null | grep -viE "$SECRET_IGNORE" | sort -u)
    [ -z "$found" ] && return 0
    fresh=$(grep -F -x -v -f "$SECRETS_KNOWN" <<<"$found" || true)
    [ -z "$fresh" ] && return 0
    echo "$found" >> "$SECRETS_KNOWN"   # remember them so they are not reported again
    local n; n=$(wc -l <<<"$fresh")
    local list; list=$(head -n 10 <<<"$fresh" | awk '{s=substr($0,1,60); print "   • " s (length($0)>60?"...":"")}')
    send_tg "🔑 ${label}: ${n} potential secrets/keys (JWT, API key, connection string etc. — DO NOT USE OR SHARE WITHOUT VERIFYING)

${list}$([ "$n" -gt 10 ] && echo $'\n'"   … +$((n-10)) more")"
}

# ------------------------- RUN ---------------------------------------
echo "[+] extra/$MOD started: $(date)"
case "$MOD" in
    ct)     ct_mode ;;
    gau)    gau_mode ;;
    alterx) alterx_mode ;;
    ep)     ep_mode ;;
    all)    ct_mode; gau_mode; alterx_mode; ep_mode ;;
esac
echo "[+] extra/$MOD finished: $(date)"
