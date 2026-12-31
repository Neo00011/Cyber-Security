#!/bin/bash
# =====================================================================
#  DELTARECON v2
#  subfinder -> dnsx -> httpx -> (optional nuclei) -> Telegram
# =====================================================================
# Data folder: the folder this script lives in, unless DELTARECON_DIR is set
DIR="${DELTARECON_DIR:-$(dirname "$(readlink -f "$0")")}"
cd "$DIR" || exit 1

export PATH=$PATH:/usr/local/go/bin:$HOME/go/bin:/usr/local/bin:/usr/bin:/bin
export LC_ALL=C.UTF-8

# ------------------------- SETTINGS ----------------------------------
SCOPE="scope.txt"              # one root domain per line (example.com or *.example.com)
OOS="out_of_scope.txt"         # optional: out-of-scope domains (one domain/substring per line)
ENV_FILE="$DIR/.env"           # TELEGRAM_TOKEN=... and TELEGRAM_CHAT_ID=...

MISS_THRESHOLD=3     # Consecutive FULL scans a domain must be missing before it counts as "removed"
DIGEST_HOUR=9        # Non-priority events are sent once a day, as a digest, after this hour
ALL_INSTANT=0        # 1 = no digest, everything is sent immediately
NUCLEI_ENABLED=0     # 1 = run a limited nuclei scan on new domains (read the program rules first!)
HEARTBEAT_DAYS=7     # How often (in days) to send the "system is running" message
HTTPX_THREADS=10
HTTPX_RL=5
CONFIRM_WAIT=${CONFIRM_WAIT:-20}   # Delay before re-checking a status code change (seconds)

# A dead (NXDOMAIN) CNAME target on one of these services is a "takeover candidate" and is reported immediately.
# Other dead CNAMEs are low priority and only show up in the daily digest.
TAKEOVER_SERVICES='(azurewebsites[.]net|cloudapp[.]azure[.]com|cloudapp[.]net|trafficmanager[.]net|azureedge[.]net|azurefd[.]net|azure-api[.]net|blob[.]core[.]windows[.]net|elasticbeanstalk[.]com|s3[.-][a-z0-9.-]*amazonaws[.]com|herokuapp[.]com|herokudns[.]com|github[.]io|netlify[.]app|surge[.]sh|vercel[.]app|fly[.]dev)$'

# Domains containing these words are "priority" and are reported immediately
PRIORITY_REGEX='(^|[.-])(admin|administrator|dev|develop|staging|stage|stg|test|testing|uat|qa|internal|intranet|jenkins|gitlab|git|vpn|beta|sandbox|panel|backup|old|debug|grafana|kibana|jira|sso|login|api)[0-9]*([.-]|$)'

# ------------------------- FILES -------------------------------------
W="$DIR/work"; mkdir -p "$W"
DB="domain_db.tsv"                 # domain <TAB> miss_count <TAB> status_code <TAB> active/removed
TAKEOVER_LOG="takeover_reported.txt"
DIGEST_EVENTS="digest_events.tsv"
DIGEST_DETAILS="digest_details.tsv"
TG_LOG="$DIR/telegram_debug.log"
CRON_LOG="$DIR/cron.log"
S_FULL=".last_full_scan"
S_DIGEST=".last_digest"
S_HEARTBEAT=".last_heartbeat"

touch "$DIGEST_EVENTS" "$DIGEST_DETAILS" "$TAKEOVER_LOG"

# Read the token from .env (needed under cron)
if [ -f "$ENV_FILE" ]; then set -a; source "$ENV_FILE"; set +a; fi
if [ -z "$TELEGRAM_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo "[-] TELEGRAM_TOKEN / TELEGRAM_CHAT_ID is not set (check .env)."; exit 1
fi

# Required tools
REQUIRED="subfinder dnsx httpx"
[ "$NUCLEI_ENABLED" = 1 ] && REQUIRED="$REQUIRED nuclei"
for t in $REQUIRED; do
    command -v "$t" >/dev/null 2>&1 || { echo "[-] $t not found."; exit 1; }
done

# ------------------------- LOCK --------------------------------------
LOCKFILE="/tmp/deltarecon_$(basename "$DIR").lock"
if [ -f "$LOCKFILE" ]; then
    PID=$(cat "$LOCKFILE")
    if ps -p "$PID" > /dev/null 2>&1; then
        echo "[-] Previous scan is still running, skipping."; exit 0
    fi
    rm -f "$LOCKFILE"
fi
echo $$ > "$LOCKFILE"
trap 'rm -f "$LOCKFILE"' EXIT

# ------------------------- HELPERS -----------------------------------
# Keep logs small: above 1MB, keep the last 500 lines (truncates in place so cron is not broken)
trim_log() {
    local f="$1" s
    [ -f "$f" ] || return 0
    s=$(stat -c%s "$f" 2>/dev/null || echo 0)
    if [ "$s" -gt 1048576 ]; then
        tail -n 500 "$f" > "$f.tmp"; cat "$f.tmp" > "$f"; rm -f "$f.tmp"
    fi
}
trim_log "$TG_LOG"; trim_log "$CRON_LOG"

_tg_post() {
    local resp
    resp=$(curl -s --max-time 20 -X POST "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "disable_web_page_preview=true" \
        --data-urlencode "text=${TARGET_NAME:+[$TARGET_NAME] }$1")
    echo "$(date '+%F %T') - $resp" >> "$TG_LOG"
    sleep 1
}

# Splits by line (stays under the 4096 limit, never cuts a domain in half). Sends plain text.
send_tg() {
    local text="$1" chunk="" line
    [ -z "$text" ] && return 0
    while IFS= read -r line; do
        line="${line:0:1000}"
        if [ $(( ${#chunk} + ${#line} + 1 )) -gt 3900 ]; then
            _tg_post "$chunk"; chunk=""
        fi
        chunk+="$line"$'\n'
    done <<< "$text"
    [ -n "$chunk" ] && _tg_post "$chunk"
    return 0
}

# section TYPE TITLE EVENT_FILE DETAIL_FILE -> prints a formatted report section
section() {
    awk -F'\t' -v type="$1" -v title="$2" '
        FILENAME==ARGV[1] { z[$1]=$2; next }
        $1==type {
            n++; l = l "  • " $2
            if ($3!="") l = l "  (" $3 ")"
            if ($2 in z) l = l "\n      ↳ " z[$2]
            l = l "\n"
        }
        END { if (n) printf "%s (%d)\n%s", title, n, l }
    ' "$4" "$3"
}

# add TYPE TITLE EVENTS DETAILS -> appends to REPORT (nothing if empty)
add() {
    local s
    s=$(section "$@")
    [ -n "$s" ] && REPORT+="$s"$'\n\n'
    return 0
}

TODAY=$(date +%F)
echo "[+] Scan started: $(date)"

# ------------------------- 0. PREPARATION ----------------------------
[ -s "$SCOPE" ] || { echo "[-] $SCOPE is empty or missing."; exit 1; }
sed 's/^\*\.//; s/\r$//; s/^[ \t]*//; s/[ \t]*$//' "$SCOPE" | grep -v '^$' | sort -u > "$W/scope_clean.txt"

FIRST=0; [ -s "$DB" ] || FIRST=1

# One FULL scan per day (-all + miss counter + httpx check of every domain)
FULL=0
if [ "$FIRST" = 1 ] || [ "$(cat "$S_FULL" 2>/dev/null)" != "$TODAY" ]; then FULL=1; fi

# ------------------------- 1. SUBFINDER ------------------------------
if [ "$FULL" = 1 ]; then
    timeout 30m subfinder -dL "$W/scope_clean.txt" -all -silent -timeout 20 -max-time 20 -es threatcrowd,leakix -r 1.1.1.1,8.8.8.8 2>/dev/null > "$W/raw_subfinder.txt"
else
    timeout 30m subfinder -dL "$W/scope_clean.txt" -silent -timeout 20 -max-time 20 -es threatcrowd,leakix -r 1.1.1.1,8.8.8.8 2>/dev/null > "$W/raw_subfinder.txt"
fi

tr 'A-Z' 'a-z' < "$W/raw_subfinder.txt" | grep -E '^[a-z0-9._-]+$' | sort -u > "$W/raw.txt"
if [ -s "$OOS" ]; then
    grep -v -F -f "$OOS" "$W/raw.txt" > "$W/raw2.txt" || true
    mv "$W/raw2.txt" "$W/raw.txt"
fi

if [ ! -s "$W/raw.txt" ]; then
    send_tg "⚠️ Subfinder returned nothing, scan skipped. (network / API limit?)"
    exit 1
fi

# ------------------------- 2. DNS RESOLUTION -------------------------
dnsx -l "$W/raw.txt" -retry 2 -t 50 -silent -nc 2>/dev/null | sort -u > "$W/seen.txt"

if [ ! -s "$W/seen.txt" ]; then
    send_tg "⚠️ dnsx could not resolve any domain, scan skipped. (DNS/network problem?)"
    exit 1
fi

# Safety: if a full scan resolves less than half of the active domains, treat it as broken
if [ "$FIRST" = 0 ] && [ "$FULL" = 1 ]; then
    ACTIVE_COUNT=$(awk -F'\t' '$4=="active"' "$DB" | wc -l)
    RESOLVED_COUNT=$(wc -l < "$W/seen.txt")
    if [ "$ACTIVE_COUNT" -ge 20 ] && [ $((RESOLVED_COUNT*100)) -lt $((ACTIVE_COUNT*50)) ]; then
        send_tg "⚠️ Full scan resolved only ${RESOLVED_COUNT} domains (${ACTIVE_COUNT} active in the database). Scan looks suspicious, database not updated."
        exit 1
    fi
fi

# ------------------------- 3. TAKEOVER (dangling CNAME) --------------
: > "$W/takeover_events.txt"
dnsx -l "$W/raw.txt" -cname -resp -retry 2 -t 50 -silent -nc 2>/dev/null \
  | awk '{gsub(/[\[\]]/,""); t=$3; sub(/\.$/,"",t); if ($2=="CNAME" && t!="") print $1"\t"t}' \
  | sort -u > "$W/cname_map.tsv"

if [ -s "$W/cname_map.tsv" ]; then
    cut -f2 "$W/cname_map.tsv" | sort -u > "$W/cname_targets.txt"
    dnsx -l "$W/cname_targets.txt" -retry 2 -t 50 -silent -nc 2>/dev/null | sort -u > "$W/cname_resolved.txt"
    # (DNS is known to work at this point: the resolved domain list above is not empty)
    grep -F -x -v -f "$W/cname_resolved.txt" "$W/cname_targets.txt" > "$W/cname_dangling.txt" || true
    if [ -s "$W/cname_dangling.txt" ]; then
        # verify a second time (rule out temporary DNS errors)
        dnsx -l "$W/cname_dangling.txt" -retry 3 -silent -nc 2>/dev/null | sort -u > "$W/cname_resolved2.txt"
        grep -F -x -v -f "$W/cname_resolved2.txt" "$W/cname_dangling.txt" > "$W/cname_confirmed.txt" || true
        if [ -s "$W/cname_confirmed.txt" ]; then
            awk -F'\t' -v re="$TAKEOVER_SERVICES" 'FILENAME==ARGV[1]{h[$1]=1;next} ($2 in h){print (($2 ~ re) ? "TAKEOVER" : "DEAD_CNAME") "\t"$1"\tCNAME → "$2}' \
                "$W/cname_confirmed.txt" "$W/cname_map.tsv" | sort -u > "$W/takeover_candidates.txt"
            # drop the ones already reported
            grep -F -x -v -f "$TAKEOVER_LOG" "$W/takeover_candidates.txt" > "$W/takeover_events.txt" || true
            cat "$W/takeover_events.txt" >> "$TAKEOVER_LOG"
        fi
    fi
fi

# ------------------------- 4. HTTPX (status codes) -------------------
# Full scan checks everything, quick scan only checks new / returning domains
if [ "$FIRST" = 1 ] || [ "$FULL" = 1 ]; then
    cp "$W/seen.txt" "$W/httpx_targets.txt"
else
    awk -F'\t' 'FILENAME==ARGV[1]{if($4=="active")a[$1]=1;next} !($0 in a)' "$DB" "$W/seen.txt" > "$W/httpx_targets.txt"
fi

: > "$W/httpx_raw.txt"
if [ -s "$W/httpx_targets.txt" ]; then
    httpx -l "$W/httpx_targets.txt" -threads "$HTTPX_THREADS" -rl "$HTTPX_RL" -timeout 10 -retries 2 \
          -status-code -silent -nc 2>/dev/null > "$W/httpx_raw.txt"
fi

# "domain <TAB> code" ; hosts that do not answer get "-"
awk '{u=$1; sub(/^https?:\/\//,"",u); sub(/[:\/].*$/,"",u); c=$2; gsub(/[\[\]]/,"",c); if (u!="" && c!="") print u"\t"c}' \
    "$W/httpx_raw.txt" | sort -u -k1,1 > "$W/httpx_codes.tsv"
awk -F'\t' 'FILENAME==ARGV[1]{k[$1]=$2;next} {print $1"\t"(($1 in k)?k[$1]:"-")}' \
    "$W/httpx_codes.tsv" "$W/httpx_targets.txt" > "$W/httpx.tsv"

# ------------------------- 4b. CONFIRM STATUS CHANGES ----------------
# Re-check hosts whose code seems to have changed. Unconfirmed or transient (429/502/503/504) codes
# become "-": no event, and the old code is kept. (filters flapping such as https timeout -> http 301)
if [ "$FIRST" = 0 ] && [ -s "$W/httpx.tsv" ]; then
    awk -F'\t' 'FILENAME==ARGV[1]{if($4=="active")k[$1]=$3;next} ($1 in k) && $2!="-" && k[$1]!="-" && k[$1]!=$2 {print $1}' \
        "$DB" "$W/httpx.tsv" > "$W/status_candidates.txt"
    if [ -s "$W/status_candidates.txt" ]; then
        sleep "$CONFIRM_WAIT"
        httpx -l "$W/status_candidates.txt" -threads "$HTTPX_THREADS" -rl "$HTTPX_RL" -timeout 10 -retries 2 \
              -status-code -silent -nc 2>/dev/null \
          | awk '{u=$1; sub(/^https?:\/\//,"",u); sub(/[:\/].*$/,"",u); c=$2; gsub(/[\[\]]/,"",c); if (u!="" && c!="") print u"\t"c}' \
          | sort -u -k1,1 > "$W/status_confirmed.tsv"
        awk -F'\t' 'FILENAME==ARGV[1]{a[$1]=1;next} FILENAME==ARGV[2]{t[$1]=$2;next}
            { c=$2
              if (($1 in a) && (!($1 in t) || t[$1]!=c || c ~ /^(429|502|503|504)$/)) c="-"
              print $1"\t"c }' "$W/status_candidates.txt" "$W/status_confirmed.tsv" "$W/httpx.tsv" > "$W/httpx2.tsv"
        mv "$W/httpx2.tsv" "$W/httpx.tsv"
    fi
fi

# ------------------------- 5. COMPARISON -----------------------------
EVENTS="$W/events.txt"
: > "$EVENTS"; : > "$W/diff_events.txt"
cat "$W/takeover_events.txt" >> "$EVENTS"

if [ "$FIRST" = 1 ]; then
    # On the first run, existing dead CNAMEs are only recorded (takeover_reported.txt), not reported
    FIRST_CNAME_COUNT=$(wc -l < "$EVENTS")
    : > "$EVENTS"
    awk -F'\t' 'FILENAME==ARGV[1]{k[$1]=$2;next} {print $1"\t0\t"(($1 in k)?k[$1]:"-")"\tactive"}' \
        "$W/httpx.tsv" "$W/seen.txt" | sort -t$'\t' -k1,1 > "$DB"
else
    awk -F'\t' -v limit="$MISS_THRESHOLD" -v full="$FULL" -v dbout="$DB.new" -v evout="$W/diff_events.txt" '
    FILENAME==ARGV[1] { oldcount[$1]=$2; oldcode[$1]=$3; oldstate[$1]=$4; order[++n]=$1; next }
    FILENAME==ARGV[2] { seen[$1]=1; next }
    FILENAME==ARGV[3] { checked[$1]=1; code[$1]=$2; next }
    END {
      for (d in seen) {
        if (d in checked) nc = code[d]; else nc = (d in oldcode ? oldcode[d] : "-")
        # a temporary timeout must not overwrite the old code
        save = nc
        if (nc=="-" && (d in oldcode) && oldcode[d]!="") save = oldcode[d]
        if (!(d in oldstate)) {
          print "NEW\t" d "\t" nc > evout
          print d "\t0\t" nc "\tactive" > dbout
        } else if (oldstate[d]=="removed") {
          print "BACK\t" d "\t" nc > evout
          print d "\t0\t" nc "\tactive" > dbout
        } else {
          if ((d in checked) && nc!="-" && oldcode[d]!="-" && oldcode[d]!=nc)
            print "STATUS\t" d "\t" oldcode[d] " → " nc > evout
          print d "\t0\t" save "\tactive" > dbout
        }
      }
      for (i=1; i<=n; i++) {
        d = order[i]
        if (d in seen) continue
        if (oldstate[d]=="removed") { print d "\t" oldcount[d] "\t" oldcode[d] "\tremoved" > dbout; continue }
        if (full != 1) { print d "\t" oldcount[d] "\t" oldcode[d] "\tactive" > dbout; continue }
        s = oldcount[d] + 1
        if (s >= limit) {
          print "REMOVED\t" d "\t" oldcode[d] > evout
          print d "\t" s "\t" oldcode[d] "\tremoved" > dbout
        } else {
          print d "\t" s "\t" oldcode[d] "\tactive" > dbout
        }
      }
    }' "$DB" "$W/seen.txt" "$W/httpx.tsv"
    [ -f "$DB.new" ] && sort -t$'\t' -k1,1 "$DB.new" > "$DB" && rm -f "$DB.new"
    cat "$W/diff_events.txt" >> "$EVENTS"
fi

[ "$FULL" = 1 ] && echo "$TODAY" > "$S_FULL"

# ------------------------- 6. ENRICHMENT (new / returning) -----------
DETAILS="$W/details.tsv"; : > "$DETAILS"
awk -F'\t' '$1=="NEW"||$1=="BACK"{print $2}' "$EVENTS" | sort -u > "$W/details_targets.txt"
if [ "$FIRST" = 0 ] && [ -s "$W/details_targets.txt" ]; then
    httpx -l "$W/details_targets.txt" -threads "$HTTPX_THREADS" -rl "$HTTPX_RL" -timeout 7 -retries 1 \
          -title -tech-detect -server -status-code -silent -nc 2>/dev/null \
      | awk '{u=$1; sub(/^https?:\/\//,"",u); sub(/[:\/].*$/,"",u); sub(/^[^ ]+ ?/,""); if (u!="") print u"\t"$0}' \
      | sort -u -k1,1 > "$DETAILS"
fi

# ------------------------- 7. NUCLEI (optional, new domains) ---------
NUCLEI_MSG=""
if [ "$NUCLEI_ENABLED" = 1 ] && [ -s "$DETAILS" ]; then
    cut -f1 "$DETAILS" | sort -u > "$W/nuclei_targets.txt"
    timeout 30m nuclei -l "$W/nuclei_targets.txt" -severity high,critical \
        -tags takeover,exposure,misconfig -rl 10 -c 5 -silent -nc 2>/dev/null > "$W/nuclei_output.txt"
    if [ -s "$W/nuclei_output.txt" ]; then
        NUCLEI_MSG="🎯 NUCLEI FINDINGS
$(head -n 30 "$W/nuclei_output.txt")"
    fi
fi

# ------------------------- 8. PRIORITY SPLIT -------------------------
PRIO="$W/events_priority.txt"; NORM="$W/events_normal.txt"; : > "$PRIO"; : > "$NORM"
awk -F'\t' -v re="$PRIORITY_REGEX" -v prio="$PRIO" -v norm="$NORM" -v all="$ALL_INSTANT" '
    all==1 { print > prio; next }
    $1=="TAKEOVER" { print > prio; next }
    ($1=="NEW"||$1=="BACK"||$1=="STATUS") && ($2 ~ re) { print > prio; next }
    { print > norm }' "$EVENTS"

# ------------------------- 9. INSTANT ALERTS -------------------------
REPORT=""
add TAKEOVER "🚨 TAKEOVER CANDIDATE (dead CNAME on a takeover-prone service)" "$PRIO" "$DETAILS"
add NEW      "🔥 PRIORITY NEW DOMAINS"     "$PRIO" "$DETAILS"
add BACK     "🔵 BACK ONLINE (priority)"   "$PRIO" "$DETAILS"
add STATUS   "🟡 STATUS CHANGED (priority)" "$PRIO" "$DETAILS"
# The next two only show up here when ALL_INSTANT=1
add REMOVED    "🔴 REMOVED (missing for ${MISS_THRESHOLD} full scans)" "$PRIO" "$DETAILS"
add DEAD_CNAME "⚪ DEAD CNAME (low priority)" "$PRIO" "$DETAILS"
[ -n "$NUCLEI_MSG" ] && REPORT+="$NUCLEI_MSG"$'\n\n'

if [ "$FIRST" = 1 ]; then
    TOTAL=$(wc -l < "$DB")
    send_tg "🚀 System initialized. ${TOTAL} domains stored. (${FIRST_CNAME_COUNT} existing dead CNAMEs recorded, not reported.)"
    echo "$(date +%s)" > "$S_HEARTBEAT"
    echo "$TODAY" > "$S_DIGEST"
    echo "[+] First scan finished."
    exit 0
fi

if [ -n "$REPORT" ]; then
    send_tg "📊 RECON - $(date +'%Y-%m-%d %H:%M') ($([ "$FULL" = 1 ] && echo FULL || echo QUICK))

${REPORT}"
fi

# ------------------------- 10. DAILY DIGEST --------------------------
cat "$NORM" >> "$DIGEST_EVENTS"
cat "$DETAILS" >> "$DIGEST_DETAILS"

HOUR=$((10#$(date +%H)))
if [ -s "$DIGEST_EVENTS" ] && [ "$HOUR" -ge "$DIGEST_HOUR" ] && [ "$(cat "$S_DIGEST" 2>/dev/null)" != "$TODAY" ]; then
    REPORT=""
    add NEW        "🟢 NEW DOMAINS"               "$DIGEST_EVENTS" "$DIGEST_DETAILS"
    add BACK       "🔵 BACK ONLINE"               "$DIGEST_EVENTS" "$DIGEST_DETAILS"
    add REMOVED    "🔴 REMOVED"                   "$DIGEST_EVENTS" "$DIGEST_DETAILS"
    add STATUS     "🟡 STATUS CODE CHANGES"       "$DIGEST_EVENTS" "$DIGEST_DETAILS"
    add DEAD_CNAME "⚪ DEAD CNAME (low priority)" "$DIGEST_EVENTS" "$DIGEST_DETAILS"
    if [ -n "$REPORT" ]; then
        send_tg "🗞 DAILY DIGEST - $(date +'%Y-%m-%d')

${REPORT}Total active: $(awk -F'\t' '$4=="active"' "$DB" | wc -l)"
    fi
    : > "$DIGEST_EVENTS"; : > "$DIGEST_DETAILS"
    echo "$TODAY" > "$S_DIGEST"
fi

# ------------------------- 11. HEARTBEAT -----------------------------
NOW=$(date +%s)
LAST=$(cat "$S_HEARTBEAT" 2>/dev/null || echo 0)
if [ $((NOW - LAST)) -ge $((HEARTBEAT_DAYS * 86400)) ]; then
    send_tg "💚 System is running. Active: $(awk -F'\t' '$4=="active"' "$DB" | wc -l) | Removed: $(awk -F'\t' '$4=="removed"' "$DB" | wc -l) | Last full scan: $(cat "$S_FULL" 2>/dev/null)"
    echo "$NOW" > "$S_HEARTBEAT"
fi

echo "[+] Scan finished: $(date)"
