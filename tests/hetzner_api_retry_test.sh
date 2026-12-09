#!/usr/bin/env bash
# hetzner_api_retry_test.sh — Regressionstest: voruebergehende Fehler der
# Hetzner-API werden wiederholt (Vorfall 2026-12-09).
#
# FEHLERBILD
# Der Wochenlauf am 2026-12-09 brach nach 11 s ab:
#     FEHLER: Token-Check HTTP 500
# check_offsite_token() wertete jeden Status ausser 200 als endgueltig. Ein
# einzelner Serverfehler bei Hetzner kostete so das komplette Wochen-Backup.
# hetzner_api() (Snapshot-Liste, Action-Status) hatte dieselbe Luecke.
#
# DIESER TEST PRUEFT (mit nachgebildetem curl, ohne Netz)
#   1. Token-Check: 500, 500, 200          -> OK nach 3 Aufrufen
#   2. Token-Check: 401                    -> sofort FEHLER, 1 Aufruf
#   3. Token-Check: immer 503              -> FEHLER nach HETZNER_API_RETRIES Aufrufen
#   4. Token-Check: keine Antwort (000), dann 200 -> OK
#   5. hetzner_api GET: 502, 200           -> HTTP_CODE=200 nach 2 Aufrufen
#   6. hetzner_api POST: 500               -> KEINE Wiederholung (Duplikatschutz)
#   7. KONTROLL-NEGATIV: die alte Funktion bricht bei 500, 200 nach 1 Aufruf ab
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$REPO_ROOT/offsite-backup/scripts/backup_nas.sh"
fails=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Funktionen aus dem Skript extrahieren (ohne es auszufuehren).
extract() {
  awk -v name="$1" '
    $0 ~ "^"name"\\(\\) \\{" { on=1 }
    on { print }
    on && /^}/ { exit }
  ' "$TARGET"
}

LIB="$WORK/lib.sh"
{
  echo 'HETZNER_API_RETRIES=5'
  echo 'HETZNER_API_RETRY_SLEEP=0'
  echo 'HTTP_CODE="000"; HTTP_BODY=""'
  echo 'OFFSITE_TOKEN_LOCAL="x"'
  extract is_transient_http
  extract check_offsite_token
  extract hetzner_api
  extract _hetzner_api_once
} > "$LIB"

# curl-Attrappe: gibt der Reihe nach die Status aus $WORK/codes aus
# (letzter Wert bleibt stehen), zaehlt Aufrufe in $WORK/calls.
cat > "$WORK/curl" <<'EOF'
#!/usr/bin/env bash
n=$(( $(cat "$STUB_DIR/calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_DIR/calls"
code="$(sed -n "${n}p" "$STUB_DIR/codes")"
[[ -n "$code" ]] || code="$(tail -n 1 "$STUB_DIR/codes")"
if [[ "$code" == "000" ]]; then echo "curl: (6) Could not resolve host" >&2; exit 6; fi
printf '{"ok":true}\n%s' "$code"
EOF
chmod +x "$WORK/curl"

run_case() { # name codes-csv snippet expect-output expect-calls
  local name="$1" codes="$2" snippet="$3" want="$4" want_calls="$5" out calls
  tr ',' '\n' <<<"$codes" > "$WORK/codes"; rm -f "$WORK/calls"
  out="$(STUB_DIR="$WORK" PATH="$WORK:$PATH" bash -c "set -euo pipefail; source '$LIB'; $snippet" 2>/dev/null | tail -n 1)"
  calls="$(cat "$WORK/calls" 2>/dev/null || echo 0)"
  if [[ "$out" == "$want" && "$calls" == "$want_calls" ]]; then
    echo "OK   [$name] $out ($calls Aufrufe)"
  else
    echo "FAIL [$name] erwartet '$want' / $want_calls Aufrufe, erhalten '$out' / $calls"
    fails=$(( fails + 1 ))
  fi
}

if [[ ! -f "$TARGET" ]] || ! grep -q '^is_transient_http() {' "$TARGET"; then
  echo "FAIL [setup] is_transient_http fehlt in $TARGET"
  exit 1
fi

run_case "token 500,500,200" "500,500,200" \
  'check_offsite_token t 1 && echo RC0 || echo RC1' "RC0" 3
run_case "token 401"         "401" \
  'check_offsite_token t 1 && echo RC0 || echo RC1' "RC1" 1
run_case "token immer 503"   "503" \
  'check_offsite_token t 1 && echo RC0 || echo RC1' "RC1" 5
run_case "token 000,200"     "000,200" \
  'check_offsite_token t 1 && echo RC0 || echo RC1' "RC0" 2
run_case "api GET 502,200"   "502,200" \
  'hetzner_api GET /1/snapshots; echo "code=$HTTP_CODE"' "code=200" 2
run_case "api POST 500"      "500,200" \
  'hetzner_api POST /1/snapshots "{}"; echo "code=$HTTP_CODE"' "code=500" 1

# KONTROLL-NEGATIV: alte Form (ohne Wiederholung) muss am ersten 500 scheitern.
OLD="$WORK/old.sh"
cat > "$OLD" <<'EOF'
check_offsite_token() {
  local token="$1" box_id="$2"
  local out http
  out="$(curl -sS -H "Authorization: Bearer $token" \
        "https://api.hetzner.com/v1/storage_boxes/${box_id}" \
        -w $'\n%{http_code}' || true)"
  http="${out##*$'\n'}"
  case "$http" in
    200) return 0 ;;
    *) return 1 ;;
  esac
}
EOF
printf '500\n200\n' > "$WORK/codes"; rm -f "$WORK/calls"
neg="$(STUB_DIR="$WORK" PATH="$WORK:$PATH" bash -c "set -euo pipefail; source '$OLD'; check_offsite_token t 1 && echo RC0 || echo RC1" 2>/dev/null)"
if [[ "$neg" == "RC1" && "$(cat "$WORK/calls")" == "1" ]]; then
  echo "OK   [kontroll-negativ] alter Token-Check scheitert am ersten 500 - Test ist aussagekraeftig"
else
  echo "FAIL [kontroll-negativ] erwartet RC1/1 Aufruf, erhalten '$neg'/$(cat "$WORK/calls")"
  fails=$(( fails + 1 ))
fi

if (( fails > 0 )); then
  echo "$fails Fehler"; exit 1
fi
echo "Alle Faelle gruen"
