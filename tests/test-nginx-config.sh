#!/usr/bin/env bash
# Trockenlauf von nginx-config.yml (Server-Skript des Schritts "apply") gegen ein temporäres
# Verzeichnis mit einer Attrappe für docker (läuft auf macOS und Linux). Es wird nichts ausgerollt.
#
# Aufruf: tests/test-nginx-config.sh [workflow.yml]   (Standard: .github/workflows/nginx-config.yml)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="${1:-$HERE/../.github/workflows/nginx-config.yml}"
WORK="$(mktemp -d /tmp/ngx-test.XXXXXX)"
WORK="$(realpath "$WORK" 2>/dev/null || echo "$WORK")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FEHLT $1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (erwartet '$2', erhalten '$3')"; fi; }

BIN="$WORK/bin"; mkdir -p "$BIN"
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > "$BIN/sha256sum"
fi
cat > "$BIN/docker" <<'FAKE'
#!/bin/bash
# Attrappe. FAKE_VIEW = Datei, die der Container als nginx.conf sieht (Standard: die Zieldatei selbst,
# wie bei einem Bind-Mount derselben Inode).
echo "docker $*" >> "$FAKE_LOG"
if [ "$1" = "inspect" ]; then
  if [ "${FAKE_DOWN:-}" = "1" ]; then echo false; else echo true; fi
  exit 0
fi
if [ "$1" = "logs" ]; then
  # Protokoll des Containers seit dem Reload: nur FAKE_LOG_LINE (falls gesetzt), und nur wenn schon neu geladen wurde
  [ "${FAKE_LOGS_FAIL:-}" = "1" ] && exit 1
  if [ -f "$FAKE_PROCS.gen" ] && [ -n "${FAKE_LOG_LINE:-}" ]; then
    echo "$FAKE_LOG_LINE"
    # FAKE_LOG_BIG=1: danach rund 200 kB harmlose Zeilen (Treffer steht am Anfang)
    [ "${FAKE_LOG_BIG:-}" = "1" ] && head -c 200000 /dev/zero | tr '\0' 'x' | fold -w 100
  fi
  exit 0
fi
if [ "$1" = "exec" ]; then
  shift 2
  case "$*" in
    "sh -c "*)
      # Prozessliste des Containers (Master/Worker), wie das /proc-Skript sie ausgibt
      [ "${FAKE_PROCS_FAIL:-}" = "1" ] && exit 1
      cat "$FAKE_PROCS"; exit 0 ;;
    "cat "*) cat "${FAKE_VIEW:-$FAKE_TARGET}"; exit 0 ;;
    "nginx -t")
      if [ -n "${FAKE_SIGNAL:-}" ]; then kill -"$FAKE_SIGNAL" "$PPID"; sleep 1; exit 0; fi
      echo "nginx -t sah: $(shasum -a 256 "${FAKE_VIEW:-$FAKE_TARGET}" | cut -c1-12)" >> "$FAKE_LOG"
      if [ "${FAKE_NGINX_T_FAIL:-}" = "1" ]; then echo "nginx: [emerg] simuliert" >&2; exit 1; fi
      exit 0 ;;
    "nginx -s reload")
      if [ "${FAKE_RELOAD_FAIL:-}" = "1" ]; then echo "reload simuliert fehlgeschlagen" >&2; exit 1; fi
      # Signal angekommen. Neue Worker nur, wenn nicht FAKE_NO_NEW_WORKERS=1 (Konfiguration nicht übernommen)
      GEN=$(cat "$FAKE_PROCS.gen" 2>/dev/null || echo 0); GEN=$((GEN + 1)); echo "$GEN" > "$FAKE_PROCS.gen"
      # Ist die Deploy-Sperre in diesem Moment noch gehalten? (Rücknahme muss unter der Sperre laufen)
      echo "reload gen=$GEN sperre_gehalten=$([ -e "$FAKE_TARGET_DIR/.deploy.lock.held" ] && echo 1 || echo 0)" >> "$FAKE_LOG"
      MASTER=1; [ "${FAKE_MASTER_CHANGE:-}" = "1" ] && MASTER=99
      if [ "${FAKE_ONLY_MASTER_FIRST:-}" = "1" ] && [ "$GEN" = "1" ]; then
        # alle neuen Worker gescheitert: nur der Master lebt
        printf 'M %s\n' "$MASTER" > "$FAKE_PROCS"
      elif [ "${FAKE_NO_NEW_WORKERS_ALWAYS:-}" = "1" ] || { [ "${FAKE_NO_NEW_WORKERS:-}" = "1" ] && [ "$GEN" = "1" ]; }; then
        printf 'M %s\nW 10\nW 11\n' "$MASTER" > "$FAKE_PROCS"
      else
        printf 'M %s\nW %s\nW %s\n' "$MASTER" "$((GEN * 100))" "$((GEN * 100 + 1))" > "$FAKE_PROCS"
      fi
      exit 0 ;;
  esac
fi
exit 0
FAKE
cat > "$BIN/flock" <<'FAKE'
#!/bin/bash
# Attrappe (macOS hat kein flock): Sperre immer erhalten, außer FAKE_FLOCK_FAIL=1. Wie das echte
# flock: "-w N DATEI BEFEHL..." legt die Datei an und führt BEFEHL unter der Sperre aus. Die Sperre gilt
# als gehalten (DATEI.held), solange der aufrufende Lauf (letztes Argument = dessen PID) lebt.
echo "flock $*" >> "$FAKE_LOG"
[ "${FAKE_FLOCK_FAIL:-}" = "1" ] && exit 1
[ "$1" = "-w" ] && shift 2
if [ "$#" -ge 2 ]; then f="$1"; shift; : >> "$f" || exit 1; : > "$f.held"; "$@" & pid="${@: -1}"; while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done; rm -f "$f.held"; exit 0; fi
exit 0
FAKE
REAL_GREP="$(command -v grep)"
cat > "$BIN/grep" <<'FAKE'
#!/bin/bash
# Attrappe: der Geheimnis-Scan (erkennbar am Muster AKIA) scheitert mit Exit 2, wenn FAKE_GREP_FAIL=1
if [ "${FAKE_GREP_FAIL:-}" = "1" ]; then case "$*" in *AKIA*) exit 2 ;; esac; fi
exec "$REAL_GREP" "$@"
FAKE
export REAL_GREP
chmod +x "$BIN"/*

hash_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
inode_of() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1"; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
flat() { tr '\n' '|' < "$1"; }

# Der Schritt prüft den Zielpfad gegen ^/opt/apps/. Für den Lauf unter $WORK wird nur diese Zeichenfolge
# im extrahierten Skript angepasst; der Test "Pfad außerhalb /opt/apps" läuft mit dem Original.
extract() {
  INPUT_NGINX_SERVER_PATH="$1" INPUT_NGINX_CONTAINER="app-nginx" INPUT_NGINX_CONTAINER_PATH="/etc/nginx/nginx.conf" INPUT_DEPLOY_PATH="${TEST_DEPLOY_PATH:-}" \
    ruby "$HERE/extract-step.rb" "$WF" nginx-config apply --key script > "$WORK/orig.sh"
}

setup() { # -> SRVFILE (Serverdatei, alt), STG (Upload, neu)
  rm -rf "$WORK/srv" "$WORK/stage"; mkdir -p "$WORK/srv" "$WORK/stage"
  SRVFILE="$WORK/srv/nginx.conf"; STG="$WORK/stage/nginx.conf"
  printf 'events {}\n# alt\n' > "$SRVFILE"; chmod 640 "$SRVFILE"
  printf 'events {}\n# neu\n' > "$STG"
  : > "$WORK/fake.log"
  printf 'M 1\nW 10\nW 11\n' > "$WORK/procs"; rm -f "$WORK/procs.gen"
}
run() { # extra-env... -> Exit-Code; Ausgabe in $WORK/out
  extract "$SRVFILE"
  sed 's#\^/opt/apps/#^/#' "$WORK/orig.sh" > "$WORK/run.sh"
  env "$@" PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" FAKE_TARGET="$SRVFILE" FAKE_PROCS="$WORK/procs" FAKE_TARGET_DIR="$(dirname "$SRVFILE")" NGINX_RELOAD_WAIT_S=2 \
    IN_STAGE_FILE="$STG" IN_EXPECT_SHA="${EXPECT:-$(hash_of "$STG")}" bash "$WORK/run.sh" > "$WORK/out" 2>&1
}
nbak() { find "$WORK/srv" -name 'nginx.conf.bak-*' | wc -l | tr -d ' '; }
OLD='events {}|# alt|'

echo "== Gleich: nichts tun"
setup; cp "$STG" "$SRVFILE"
run; RC=$?
expect "Exit 0" "0" "$RC"
if grep -q 'gleich, nichts zu tun' "$WORK/out"; then ok "meldet gleich, nichts zu tun"; else fail "keine Meldung gleich"; fi
expect "keine Sicherung" "0" "$(nbak)"
expect "kein reload" "0" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"

echo "== Verschieden, alles ok: Sicherung, gleiche Inode, nginx -t, reload"
setup; INO=$(inode_of "$SRVFILE")
run; RC=$?
expect "Exit 0" "0" "$RC"
expect "Serverdatei ist die neue" "$(hash_of "$STG")" "$(hash_of "$SRVFILE")"
expect "gleiche Inode" "$INO" "$(inode_of "$SRVFILE")"
expect "eine Sicherung" "1" "$(nbak)"
expect "Sicherung enthält die alte Fassung" "$OLD" "$(cat "$WORK"/srv/nginx.conf.bak-* | tr '\n' '|')"
expect "Modus erhalten" "640" "$(mode_of "$SRVFILE")"
if grep -q "nginx -t sah: $(hash_of "$STG" | cut -c1-12)" "$WORK/fake.log"; then ok "nginx -t lief gegen die neue Fassung"; else fail "nginx -t nicht gegen die neue Fassung"; fi
expect "reload genau einmal" "1" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"
expect "kein restart" "0" "$(grep -c 'restart' "$WORK/fake.log")"

echo "== nginx -t schlägt fehl: zurückgeschrieben, rot, kein reload"
setup
run FAKE_NGINX_T_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
expect "kein reload" "0" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"

echo "== reload schlägt fehl: zurückgeschrieben, rot"
setup
run FAKE_RELOAD_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"

echo "== Container sieht die neue Datei nicht (alte Inode): zurückgeschrieben, rot"
setup; printf 'events {}\n# alt\n' > "$WORK/stale.conf"
run FAKE_VIEW="$WORK/stale.conf"; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
expect "kein nginx -t" "0" "$(grep -c 'nginx -t' "$WORK/fake.log")"

echo "== Leere Datei: nichts geschrieben"
setup; : > "$STG"
run; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"
expect "keine Sicherung" "0" "$(nbak)"
setup; printf '  \n\n' > "$STG"
run; RC=$?
if [ "$RC" -ne 0 ]; then ok "nur Leerraum: rot"; else fail "nur Leerraum: nicht rot"; fi
expect "nur Leerraum: unverändert" "$OLD" "$(flat "$SRVFILE")"

echo "== Geheimnis-Muster: nichts geschrieben"
while IFS= read -r secret; do
  setup; printf 'events {}\n%s\n' "$secret" > "$STG"
  run; RC=$?
  if [ "$RC" -ne 0 ] && grep -q 'Geheimnis-Muster' "$WORK/out"; then ok "abgelehnt: ${secret:0:24}"; else fail "nicht abgelehnt: ${secret:0:24}"; fi
  expect "unverändert" "$OLD" "$(flat "$SRVFILE")"
done <<'SECRETS'
-----BEGIN RSA PRIVATE KEY-----
AKIAABCDEFGHIJKLMNOP
ghp_abcdefghijklmnopqrstuvwxyz0123456789
sk_live_abcdefghijklmnop12
proxy_set_header Authorization "Bearer abcdefghijklmnopqrstuvwxyz012";
set $x 1; # password = hunter2hunter2
SECRETS
echo "== Geheimnis-Prüfung scheitert (grep Exit 2): nicht schreiben"
setup
run FAKE_GREP_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"

echo "== Normale nginx-Zeilen sind kein Geheimnis"
setup; printf 'events {}\nhttp {\n  auth_basic_user_file /etc/nginx/htpasswd;\n  proxy_set_header Host $host;\n  limit_req_zone $binary_remote_addr zone=a:10m rate=5r/s;\n}\n' > "$STG"
run; RC=$?
expect "Exit 0" "0" "$RC"

echo "== Hash der Übertragung weicht ab: nichts geschrieben"
setup
EXPECT=0000 run; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"

echo "== Sperre nicht erhalten: nichts geschrieben"
setup
run FAKE_FLOCK_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"
setup
run; expect "Sperre wird je Lauf genommen" "1" "$(grep -c '^flock' "$WORK/fake.log")"
echo "== Sperre: dieselbe Datei wie der Deploy (<deploy-path>/.deploy.lock), nicht /tmp"
setup; run; RC=$?
expect "Exit 0" "0" "$RC"
expect "flock auf <Ordner der Serverdatei>/.deploy.lock mit Frist 300" "1" "$(grep -c -F "flock -w 300 $WORK/srv/.deploy.lock " "$WORK/fake.log")"
expect "keine eigene Sperre unter /tmp/nginx-config" "0" "$(grep -c 'nginx-config\..*\.lock' "$WORK/fake.log")"
setup; run FAKE_FLOCK_FAIL=1; RC=$?
if [ "$RC" -ne 0 ] && grep -q "Deploy-Sperre $WORK/srv/.deploy.lock nach 300 Sekunden nicht erhalten" "$WORK/out"; then ok "klare Fehlermeldung mit Datei und Frist"; else fail "Fehlermeldung zur Deploy-Sperre fehlt: $(tr '\n' '|' < "$WORK/out" | cut -c1-200)"; fi
expect "keine Sicherung bei fehlender Sperre" "0" "$(nbak)"
setup; mkdir -p "$WORK/tief"; TEST_DEPLOY_PATH="$WORK/tief" run; RC=$?
if [ "$RC" -ne 0 ] && grep -q 'nginx-server-path liegt nicht unter deploy-path' "$WORK/out"; then ok "deploy-path, unter dem die Datei nicht liegt: abgelehnt"; else fail "fremder deploy-path nicht abgelehnt"; fi
expect "unverändert bei fremdem deploy-path" "$OLD" "$(flat "$SRVFILE")"
setup; TEST_DEPLOY_PATH="$WORK" run; RC=$?
expect "expliziter deploy-path oberhalb der Datei: Exit 0" "0" "$RC"
expect "Sperre auf expliziten deploy-path" "1" "$(grep -c -F "flock -w 300 $WORK/.deploy.lock " "$WORK/fake.log")"

echo "== reload: Beleg, dass die neue Konfiguration übernommen wurde"
setup; run; RC=$?
expect "Erfolg: Exit 0" "0" "$RC"
expect "Erfolg: reload genau einmal" "1" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"
if grep -q 'neue Worker' "$WORK/out"; then ok "Erfolg meldet den Beleg (neue Worker)"; else fail "Beleg fehlt in der Ausgabe"; fi
setup; run FAKE_NO_NEW_WORKERS=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Signal gesendet, aber keine neuen Worker: rot"; else fail "ohne neue Worker nicht rot"; fi
expect "ohne neue Worker: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
expect "ohne neue Worker: erneuter reload nach der Rücknahme" "2" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"
setup; run FAKE_MASTER_CHANGE=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Master-PID wechselt: rot"; else fail "Master-PID-Wechsel nicht rot"; fi
expect "Master-Wechsel: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
setup; run FAKE_LOG_LINE='2026/11/30 10:00:00 [emerg] 7#7: bind() to 0.0.0.0:80 failed'; RC=$?
if [ "$RC" -ne 0 ]; then ok "[emerg] im Log seit dem Reload: rot"; else fail "[emerg] im Log nicht rot"; fi
expect "[emerg]: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
setup; run FAKE_LOG_LINE='2026/11/30 10:00:00 [alert] 7#7: worker process exited on signal 11'; RC=$?
if [ "$RC" -ne 0 ]; then ok "[alert] im Log seit dem Reload: rot"; else fail "[alert] im Log nicht rot"; fi
setup; run FAKE_LOG_LINE='2026/11/30 10:00:00 [warn] 7#7: conflicting server name'; RC=$?
expect "[warn] im Log ist kein Fehler" "0" "$RC"
setup; run FAKE_LOGS_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Protokoll nicht lesbar: rot (fail closed)"; else fail "unlesbares Protokoll nicht rot"; fi
expect "Protokoll nicht lesbar: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
setup; run FAKE_PROCS_FAIL=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Prozesse nicht lesbar: rot (fail closed)"; else fail "unlesbare Prozesse nicht rot"; fi
expect "Prozesse nicht lesbar: Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"
expect "Prozesse nicht lesbar: kein reload" "0" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"

echo "== Container läuft nicht: nichts geschrieben"
setup
run FAKE_DOWN=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Lauf rot"; else fail "Lauf nicht rot"; fi
expect "Serverdatei unverändert" "$OLD" "$(flat "$SRVFILE")"

echo "== Zieldatei fehlt oder ist Symlink: nichts geschrieben"
setup; rm "$SRVFILE"
run; RC=$?
if [ "$RC" -ne 0 ]; then ok "fehlende Zieldatei: rot"; else fail "fehlende Zieldatei: nicht rot"; fi
setup; mv "$SRVFILE" "$WORK/echt.conf"; ln -s "$WORK/echt.conf" "$SRVFILE"
run; RC=$?
if [ "$RC" -ne 0 ]; then ok "Symlink als Ziel: rot"; else fail "Symlink als Ziel: nicht rot"; fi
expect "Symlink-Ziel unverändert" "$OLD" "$(flat "$WORK/echt.conf")"

echo "== Pfad außerhalb /opt/apps: abgelehnt (Originalskript)"
setup
for bad in /etc/passwd /opt/apps/x/../../etc/passwd /opt/apps/x/./nginx.conf /opt/apps//x/nginx.conf; do
  extract "$bad"
  env PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" FAKE_TARGET="$SRVFILE" IN_STAGE_FILE="$STG" IN_EXPECT_SHA="$(hash_of "$STG")" bash "$WORK/orig.sh" > "$WORK/out" 2>&1; RC=$?
  if [ "$RC" -ne 0 ] && grep -q 'nginx-server-path' "$WORK/out"; then ok "abgelehnt: $bad"; else fail "nicht abgelehnt: $bad"; fi
done

echo "== Protokoll groß (rund 200 kB), Treffer am Anfang: darf nicht grün werden (SIGPIPE unter pipefail)"
setup; run FAKE_LOG_LINE='2026/11/30 10:00:00 [emerg] 7#7: bind() failed' FAKE_LOG_BIG=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "großes Protokoll mit [emerg] am Anfang: rot"; else fail "großes Protokoll mit [emerg] am Anfang: GRÜN"; fi
expect "großes Protokoll: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"

echo "== Rücknahme braucht denselben Nachweis, unter gehaltener Sperre"
setup; run FAKE_NO_NEW_WORKERS=1; RC=$?
if [ "$RC" -ne 0 ] && grep -q 'Rücknahme: alte Fassung übernommen (belegt)' "$WORK/out"; then ok "Rücknahme belegt gemeldet"; else fail "Rücknahme-Beleg fehlt: $(tr '\n' '|' < "$WORK/out" | cut -c1-300)"; fi
expect "Rücknahme: beide reloads unter gehaltener Sperre" "2" "$(grep -c 'sperre_gehalten=1' "$WORK/fake.log")"
expect "Rücknahme: kein reload ohne Sperre" "0" "$(grep -c 'sperre_gehalten=0' "$WORK/fake.log")"
setup; run FAKE_NO_NEW_WORKERS_ALWAYS=1; RC=$?
if [ "$RC" -ne 0 ] && grep -q '::error::Rücknahme nicht belegt' "$WORK/out"; then ok "Rücknahme ohne Übernahme: laut rot"; else fail "Rücknahme ohne Übernahme nicht laut: $(tr '\n' '|' < "$WORK/out" | cut -c1-300)"; fi
expect "Rücknahme ohne Übernahme: Datei trotzdem zurückgeschrieben" "$OLD" "$(flat "$SRVFILE")"

echo "== Rücknahme, wenn nach dem Vorwärts-Reload nur noch der Master lebt (keine Worker)"
setup; run FAKE_ONLY_MASTER_FIRST=1; RC=$?
if [ "$RC" -ne 0 ]; then ok "Vorwärtsweg ohne Worker: rot"; else fail "Vorwärtsweg ohne Worker nicht rot"; fi
expect "nur Master: Rücknahme sendet den zweiten reload" "2" "$(grep -c 'nginx -s reload' "$WORK/fake.log")"
if grep -q 'Rücknahme: alte Fassung übernommen (belegt)' "$WORK/out"; then ok "nur Master: Rücknahme über neue Worker belegt"; else fail "nur Master: Rücknahme nicht belegt: $(tr '\n' '|' < "$WORK/out" | cut -c1-300)"; fi
expect "nur Master: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
expect "nur Master: Prozessliste danach mit Workern" "1" "$(grep -c '^W ' "$WORK/procs" | sed 's/^[2-9]/1/')"

echo "== Signalabbruch nach dem Schreiben: Rücknahme, Exit ungleich 0"
for sig in TERM HUP INT; do
  setup; run FAKE_SIGNAL=$sig; RC=$?
  if [ "$RC" -ne 0 ]; then ok "$sig nach dem Schreiben: Exit ungleich 0"; else fail "$sig: Exit 0"; fi
  expect "$sig: Serverdatei wieder die alte" "$OLD" "$(flat "$SRVFILE")"
done

echo
echo "Ergebnis: $PASS ok, $FAIL fehlgeschlagen"
[ "$FAIL" -eq 0 ]
