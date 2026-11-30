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
if [ "$1" = "exec" ]; then
  shift 2
  case "$*" in
    "cat "*) cat "${FAKE_VIEW:-$FAKE_TARGET}"; exit 0 ;;
    "nginx -t")
      echo "nginx -t sah: $(shasum -a 256 "${FAKE_VIEW:-$FAKE_TARGET}" | cut -c1-12)" >> "$FAKE_LOG"
      if [ "${FAKE_NGINX_T_FAIL:-}" = "1" ]; then echo "nginx: [emerg] simuliert" >&2; exit 1; fi
      exit 0 ;;
    "nginx -s reload")
      if [ "${FAKE_RELOAD_FAIL:-}" = "1" ]; then echo "reload simuliert fehlgeschlagen" >&2; exit 1; fi
      exit 0 ;;
  esac
fi
exit 0
FAKE
cat > "$BIN/flock" <<'FAKE'
#!/bin/bash
# Attrappe (macOS hat kein flock): Sperre immer erhalten, außer FAKE_FLOCK_FAIL=1
echo "flock $*" >> "$FAKE_LOG"
[ "${FAKE_FLOCK_FAIL:-}" = "1" ] && exit 1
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
  INPUT_NGINX_SERVER_PATH="$1" INPUT_NGINX_CONTAINER="app-nginx" INPUT_NGINX_CONTAINER_PATH="/etc/nginx/nginx.conf" \
    ruby "$HERE/extract-step.rb" "$WF" nginx-config apply --key script > "$WORK/orig.sh"
}

setup() { # -> SRVFILE (Serverdatei, alt), STG (Upload, neu)
  rm -rf "$WORK/srv" "$WORK/stage"; mkdir -p "$WORK/srv" "$WORK/stage"
  SRVFILE="$WORK/srv/nginx.conf"; STG="$WORK/stage/nginx.conf"
  printf 'events {}\n# alt\n' > "$SRVFILE"; chmod 640 "$SRVFILE"
  printf 'events {}\n# neu\n' > "$STG"
  : > "$WORK/fake.log"
}
run() { # extra-env... -> Exit-Code; Ausgabe in $WORK/out
  extract "$SRVFILE"
  sed 's#\^/opt/apps/#^/#' "$WORK/orig.sh" > "$WORK/run.sh"
  env "$@" PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" FAKE_TARGET="$SRVFILE" \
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

echo
echo "Ergebnis: $PASS ok, $FAIL fehlgeschlagen"
[ "$FAIL" -eq 0 ]
