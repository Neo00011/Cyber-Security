#!/bin/bash
# One-time migration from the old (Turkish) file names. Stop cron first and back up the folder.
cd "${MINTEL_DIR:-$HOME/mintel}" || exit 1
mv_if() { [ -e "$1" ] && [ ! -e "$2" ] && mv "$1" "$2"; }

[ -f domain_db.tsv ] && sed -i 's/\taktif$/\tactive/; s/\tsilindi$/\tremoved/' domain_db.tsv
mv_if takeover_bildirilen.txt takeover_reported.txt
mv_if ozet_olay.tsv digest_events.tsv
mv_if ozet_zengin.tsv digest_details.tsv
for f in takeover_reported.txt digest_events.tsv; do
    [ -f "$f" ] && sed -i 's/^YENI\t/NEW\t/; s/^GERI\t/BACK\t/; s/^DURUM\t/STATUS\t/; s/^SILINDI\t/REMOVED\t/; s/^CNAME_OLU\t/DEAD_CNAME\t/' "$f"
done
mv_if .son_tam_tarama .last_full_scan
mv_if .son_ozet .last_digest
mv_if .son_saglik .last_heartbeat

mv_if ek extra
mv_if extra/ct_baz_kokler.txt extra/ct_baseline_roots.txt
mv_if extra/ct_bilinen.txt extra/ct_known.txt
mv_if extra/ct_yeni_log.txt extra/ct_new_log.txt
mv_if extra/gau_yapilan.txt extra/gau_done.txt
mv_if extra/alterx_bilinen.txt extra/alterx_known.txt
mv_if extra/ep_host_bilinen.txt extra/ep_hosts_known.txt
mv_if extra/takip_hostlar.txt extra/watch_hosts.txt
mv_if extra/sir_bilinen.txt extra/secrets_known.txt
mv_if extra/js_gecmis extra/js_history
mv_if extra/.son_alterx extra/.last_alterx
mv_if extra/.ct_hata extra/.ct_errors
echo "Migration done."
