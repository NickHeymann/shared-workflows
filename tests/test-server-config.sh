#!/usr/bin/env bash
# Trockenlauf von server-config-files (Full-Deploy-Skript aus deploy-hetzner.yml) gegen ein
# temporäres Verzeichnis mit Attrappen für docker, flock, sha256sum und chmod/chown --reference
# (läuft auf macOS und Linux). Es wird kein Deploy ausgelöst.
#
# Aufruf: tests/test-server-config.sh [workflow.yml]   (Standard: .github/workflows/deploy-hetzner.yml)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="${1:-$HERE/../.github/workflows/deploy-hetzner.yml}"
EXTRACT="$HERE/extract-step.rb"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sc-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# GHCR-Anmeldeordner dieses Laufs (das Deploy-Skript verlangt ihn, Schritt "GHCR-Anmeldung in eigenem Ordner"); der Grundpfad
# ist für den Test umgebogen (tests/extract-step.rb), geschrieben wird nie nach /run.
export GHCR_BASIS_TEST="$WORK/ghcr"
export GHCR_DC_TEST="$GHCR_BASIS_TEST/test-1-abcdef012345-a1"
mkdir -p -m 700 "$GHCR_DC_TEST"
printf '{}\n' > "$GHCR_DC_TEST/config.json"

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FEHLT $1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (erwartet '$2', erhalten '$3')"; fi; }

BIN="$WORK/bin"; mkdir -p "$BIN"
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > "$BIN/sha256sum"
fi
cat > "$BIN/chmod" <<'FAKE'
#!/bin/bash
if [[ "$1" == --reference=* ]]; then ref="${1#--reference=}"; m=$(stat -c %a "$ref" 2>/dev/null || stat -f %Lp "$ref"); exec "$REAL_CHMOD" "$m" "$2"; fi
exec "$REAL_CHMOD" "$@"
FAKE
cat > "$BIN/chown" <<'FAKE'
#!/bin/bash
if [[ "$1" == --reference=* ]]; then exit 0; fi
exec "$REAL_CHOWN" "$@"
FAKE
cat > "$BIN/flock" <<'FAKE'
#!/bin/bash
# Attrappe: ohne echte Sperre (die Sperre prüft test-quick-deploy.sh), führt den Befehl aus
[ "$1" = "-w" ] && shift 2
case "$1" in *.deploy.lock) echo "flock $1" >> "${FAKE_LOG:-/dev/null}" ;; esac
shift
exec "$@"
FAKE
cat > "$BIN/timeout" <<'FAKE'
#!/bin/bash
shift; exec "$@"
FAKE
cat > "$BIN/docker" <<'FAKE'
#!/bin/bash
echo "docker $*" >> "$FAKE_LOG"
echo "DC=${DOCKER_CONFIG-} :: $*" >> "$FAKE_LOG.dc"
case "$1 $2" in
  "compose config") [ "${FAKE_FAIL:-}" = "config" ] && exit 1; printf 'app\nnginx\n'; exit 0 ;;
  "compose pull") [ "${FAKE_FAIL:-}" = "pull" ] && exit 1; exit 0 ;;
  "compose up")
    [ "${FAKE_FAIL:-}" = "up" ] && exit 1
    [ -n "${FAKE_UP_CLOBBER:-}" ] && echo "von compose verändert" > "$FAKE_UP_CLOBBER"
    exit 0 ;;
esac
if [ "$1" = "inspect" ]; then
  case "$*" in *State.Running*) [ "${FAKE_NGINX_DOWN:-}" = "1" ] && echo false || echo true ;; *) printf '%s\n' "${FAKE_LABEL-}" ;; esac
  exit 0
fi
if [ "$1" = "exec" ]; then
  case "$*" in
    *"nginx -t"*) [ "${FAKE_NGINX_T_FAIL:-}" = "1" ] && { echo "nginx: [emerg] simuliert" >&2; exit 1; }; exit 0 ;;
    *sha256sum*) echo "${FAKE_NGINX_HASH:-0}  /etc/nginx/nginx.conf"; exit 0 ;;
  esac
fi
exit 0
FAKE
REAL_CHMOD="$(command -v chmod)"; REAL_CHOWN="$(command -v chown)"
chmod +x "$BIN"/*
export REAL_CHMOD REAL_CHOWN

hash_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

setup() { # -> $SRV (deploy-path), $STG (Staging am Ziel), alte Dateien am Ziel, neue im Staging
  SRV="$WORK/srv"; STG="$WORK/stage"
  rm -rf "$SRV" "$STG"; mkdir -p "$SRV" "$STG"
  printf 'compose alt\n' > "$SRV/docker-compose.yml"; chmod 600 "$SRV/docker-compose.yml"
  printf 'nginx alt\n' > "$SRV/nginx.conf"
  printf 'compose neu\n' > "$STG/docker-compose.yml"
  printf 'nginx neu\n' > "$STG/nginx.conf"
  HC=$(hash_of "$STG/docker-compose.yml"); HN=$(hash_of "$STG/nginx.conf")
  : > "$WORK/fake.log"
}
run_full() { # extra-env... (Namen=Wert) -> Exit-Code des Deploy-Skripts; Ausgabe in $WORK/full.out
  INPUT_DEPLOY_PATH="$SRV" INPUT_APP_CONTAINER="${APP_CONTAINER-app}" INPUT_STATEFUL_SERVICES="" GITHUB_SHA_VALUE="" \
    INPUT_PRE_DEPLOY_COMMANDS="${PRE_HOOK-}" INPUT_POST_DEPLOY_COMMANDS="${POST_HOOK-}" \
    INPUT_NGINX_CONFIG_CONTAINER="${NGINX_CONTAINER-nickheymann-nginx}" INPUT_NGINX_CONFIG_FILE="${NGINX_FILE-nginx.conf}" \
    NEEDS_CONFIG_HASHES="docker-compose.yml=$HC,nginx.conf=$HN" CFG_STAGE_VALUE="$STG" \
    "$EXTRACT" "$WF" full-deploy "Deploy to Hetzner" --key script > "$WORK/full.sh"
  env "$@" PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" EXPECTED_BASE="" bash "$WORK/full.sh" > "$WORK/full.out" 2>&1
}
content() { cat "$SRV/docker-compose.yml" "$SRV/nginx.conf" | tr '\n' '|'; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

echo "== Erfolg: einspielen, sichern, Modus erhalten, verifizieren"
setup
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
expect "Dateien am Ziel sind die neuen" "compose neu|nginx neu|" "$(content)"
expect "Modus der bisherigen Datei erhalten" "600" "$(mode_of "$SRV/docker-compose.yml")"
expect "Sicherung der alten Compose-Datei mit Zeitstempel" "compose alt" "$(cat "$SRV"/docker-compose.yml.bak-*-deploy)"
expect "compose up lief nach dem Einspielen" "1" "$(grep -c '^docker compose up' "$WORK/fake.log" | head -1 | awk '{print ($1>0)}')"
grep -q 'alle Dateien am Ziel entsprechen dem Commit' "$WORK/full.out" && ok "Verifikation meldet Übereinstimmung" || fail "keine Verifikationsmeldung"
grep -q 'nginx -t -c /tmp/nginx-deploy-test.conf' "$WORK/fake.log" && ok "nginx -t vor dem Einspielen" || fail "kein nginx -t vor dem Einspielen"

echo "== Unveränderte Dateien: keine Sicherung, kein nginx -t"
setup; cp "$STG/docker-compose.yml" "$SRV/docker-compose.yml"; cp "$STG/nginx.conf" "$SRV/nginx.conf"
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
expect "keine Sicherung angelegt" "0" "$(find "$SRV" -name '*.bak-*' | wc -l | tr -d ' ')"
grep -q 'nginx-deploy-test.conf' "$WORK/fake.log" && fail "nginx -t trotz unveränderter Datei" || ok "kein nginx -t bei unveränderter Datei"

echo "== nginx -t schlägt fehl: nichts verändert, kein compose pull"
setup
run_full FAKE_NGINX_T_FAIL=1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien unverändert" "compose alt|nginx alt|" "$(content)"
expect "kein compose pull" "0" "$(grep -c '^docker compose pull' "$WORK/fake.log")"

echo "== nginx-Container läuft nicht: nichts verändert"
setup
run_full FAKE_NGINX_DOWN=1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien unverändert" "compose alt|nginx alt|" "$(content)"

echo "== Fehler nach dem Einspielen, vor compose up: Rückrollen"
for step in pull config; do
  setup
  run_full FAKE_FAIL="$step"; RC=$?
  [ "$RC" -ne 0 ] && ok "$step scheitert: Lauf rot" || fail "$step scheitert: Lauf nicht rot"
  expect "$step scheitert: Dateien zurückgerollt" "compose alt|nginx alt|" "$(content)"
  expect "$step scheitert: Modus zurückgerollt" "600" "$(mode_of "$SRV/docker-compose.yml")"
done

echo "== Fehler von compose up: neue Dateien bleiben (Container laufen mit ihnen), Lauf rot"
setup
run_full FAKE_FAIL=up; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien bleiben die neuen" "compose neu|nginx neu|" "$(content)"

echo "== Abweichung nach compose up: Lauf rot"
setup
run_full FAKE_UP_CLOBBER="$SRV/docker-compose.yml" FAKE_NGINX_HASH="$HN"; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot (Abweichung nicht erkannt)"
grep -q 'weicht nach dem Deploy vom Commit ab' "$WORK/full.out" && ok "Meldung nennt die Abweichung" || fail "keine Meldung"
echo "== Container hat die alte nginx.conf geladen: Lauf rot"
setup
run_full FAKE_NGINX_HASH=deadbeef; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot (veralteter Container nicht erkannt)"
grep -q 'nicht die ausgelieferte' "$WORK/full.out" && ok "Meldung nennt den Container" || fail "keine Meldung"

echo "== Symlink im Zielpfad: nichts außerhalb des deploy-path"
setup
mkdir -p "$WORK/draussen"; printf 'fremd\n' > "$WORK/draussen/nginx.conf"
rm -f "$SRV/nginx.conf"; ln -s "$WORK/draussen" "$SRV/conf"
mkdir -p "$STG/conf"; printf 'nginx neu\n' > "$STG/conf/nginx.conf"
HN=$(hash_of "$STG/conf/nginx.conf")
INPUT_DEPLOY_PATH="$SRV" INPUT_APP_CONTAINER=app INPUT_STATEFUL_SERVICES="" INPUT_NGINX_CONFIG_CONTAINER="" INPUT_NGINX_CONFIG_FILE="" \
  NEEDS_CONFIG_HASHES="conf/nginx.conf=$HN" CFG_STAGE_VALUE="$STG" "$EXTRACT" "$WF" full-deploy "Deploy to Hetzner" --key script > "$WORK/full.sh"
env PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" EXPECTED_BASE="" bash "$WORK/full.sh" > "$WORK/full.out" 2>&1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Datei außerhalb unverändert" "fremd" "$(cat "$WORK/draussen/nginx.conf")"
expect "keine Sicherung außerhalb" "0" "$(find "$WORK/draussen" -name '*.bak-*' | wc -l | tr -d ' ')"
expect "kein compose pull" "0" "$(grep -c '^docker compose pull' "$WORK/fake.log")"

echo "== Deploy-Sperre mit server-config-files: genau eine Sperre je Pfad, mit und ohne app-container"
# Zweimal dieselbe Datei im selben Skript zu sperren würde sich selbst blockieren (flock je geöffneter Datei).
for AC in app ""; do
  setup
  APP_CONTAINER="$AC" run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
  expect "app-container='$AC': Exit 0" "0" "$RC"
  expect "app-container='$AC': Sperre auf dem Deploy-Pfad genau einmal" "1" "$(grep -c "^flock $(cd "$SRV" && pwd -P)/.deploy.lock$" "$WORK/fake.log")"
  expect "app-container='$AC': Dateien eingespielt" "compose neu|nginx neu|" "$(content)"
done

echo "== GHCR-Anmeldeordner: jeder Docker-Aufruf des Deploys nutzt den Ordner dieses Laufs"
setup; : > "$WORK/fake.log.dc"
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
[ -s "$WORK/fake.log.dc" ] && ok "Docker wurde aufgerufen" || fail "kein Docker-Aufruf protokolliert"
expect "alle Docker-Aufrufe mit DOCKER_CONFIG=Ordner dieses Laufs" "0" "$(grep -vc "^DC=$GHCR_DC_TEST :: " "$WORK/fake.log.dc")"
expect "kein docker login im Deploy-Skript" "0" "$(grep -c '^docker login' "$WORK/fake.log")"

echo "== GHCR-Anmeldeordner: docker in pre- und post-Hooks (eval, mit \$ und Anführungszeichen) nutzt denselben Ordner"
setup; : > "$WORK/fake.log.dc"
PRE_HOOK='docker run --rm hookimg sh -c '\''echo "pre $HOME"'\''' POST_HOOK='X=1; docker compose exec -T app sh -c "echo post $X"' \
  run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Hooks: Exit 0" "0" "$RC"
expect "pre-Hook: docker run mit DOCKER_CONFIG des Laufs" "1" "$(grep -c "^DC=$GHCR_DC_TEST :: run --rm hookimg" "$WORK/fake.log.dc")"
expect "post-Hook: docker compose exec mit DOCKER_CONFIG des Laufs" "1" "$(grep -c "^DC=$GHCR_DC_TEST :: compose exec -T app" "$WORK/fake.log.dc")"
expect "Hooks: alle Docker-Aufrufe mit dem Ordner dieses Laufs" "0" "$(grep -vc "^DC=$GHCR_DC_TEST :: " "$WORK/fake.log.dc")"

echo "== GHCR-Anmeldeordner fehlt, ist Symlink oder leer: Abbruch vor jeder Änderung, kein Docker-Aufruf"
for fall in fehlt symlink leer config-symlink; do
  setup; : > "$WORK/fake.log.dc"
  SAVE="$WORK/ghcr-weg"; rm -rf "$SAVE"; mv "$GHCR_DC_TEST" "$SAVE"
  case "$fall" in
    fehlt) ;;
    symlink) ln -s "$SAVE" "$GHCR_DC_TEST" ;;
    leer) mkdir -m 700 "$GHCR_DC_TEST"; : > "$GHCR_DC_TEST/config.json" ;;
    config-symlink) mkdir -m 700 "$GHCR_DC_TEST"; ln -s "$SAVE/config.json" "$GHCR_DC_TEST/config.json" ;;
  esac
  run_full FAKE_NGINX_HASH="$HN"; RC=$?
  [ "$RC" -ne 0 ] && ok "$fall: Lauf rot" || fail "$fall: Lauf nicht rot"
  grep -q 'Nichts ausgerollt' "$WORK/full.out" && ok "$fall: Meldung nennt: nichts ausgerollt" || fail "$fall: keine Meldung"
  expect "$fall: kein Docker-Aufruf" "0" "$(wc -l < "$WORK/fake.log.dc" | tr -d ' ')"
  expect "$fall: Dateien unverändert" "compose alt|nginx alt|" "$(content)"
  rm -rf "$GHCR_DC_TEST"; mv "$SAVE" "$GHCR_DC_TEST"
done

echo "== Ordnername ungültig oder außerhalb des Grundpfads: Abbruch vor jeder Änderung"
for name in "$WORK/fremd/x-1-abcdef012345-a1" "$GHCR_BASIS_TEST/Test-1-abcdef012345-a1" "$GHCR_BASIS_TEST/test-1x-abcdef012345-a1" "$GHCR_BASIS_TEST/" ""; do
  setup; : > "$WORK/fake.log.dc"
  GHCR_DC_VALUE="$name" run_full FAKE_NGINX_HASH="$HN"; RC=$?
  [ "$RC" -ne 0 ] && ok "Name '$name': Lauf rot" || fail "Name '$name': Lauf nicht rot"
  expect "Name '$name': kein Docker-Aufruf" "0" "$(wc -l < "$WORK/fake.log.dc" | tr -d ' ')"
done

echo "== Ergebnis: $PASS ok, $FAIL fehlend"
[ "$FAIL" -eq 0 ]
