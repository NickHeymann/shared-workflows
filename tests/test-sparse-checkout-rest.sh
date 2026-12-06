#!/usr/bin/env bash
# Belegt die Ursache, die nginx-config.yml mit dem Schritt "Arbeitsverzeichnis leeren" behebt:
# Ein Sparse-Checkout (wie actions/checkout@v4 ihn für nginx-config anlegt) bleibt im nicht flüchtigen
# Runner-Verzeichnis stehen; der nächste Checkout (gleiche Befehlsfolge wie die Aktion) stellt die übrigen Dateien
# nicht her. Nach dem Leeren und frischem Checkout sind alle Dateien da. Rein lokal, kein Netz.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d /tmp/sparse-test.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FEHLT $1"; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
G() { git -c user.name=t -c user.email=t@example.invalid "$@"; }

SRC="$WORK/src"; RUN="$WORK/runner"
mkdir -p "$SRC" "$RUN"
( cd "$SRC" && G init -q -b main . && printf 'FROM scratch\n' > Dockerfile && printf 'x\n' > nginx.conf \
  && G add . && G commit -q -m eins && printf 'y\n' > neu.txt && G add . && G commit -q -m zwei ) || exit 2
C1="$(G -C "$SRC" rev-parse HEAD~1)"; C2="$(G -C "$SRC" rev-parse HEAD)"

# Lauf 1 wie nginx-config (Sparse), Lauf 2 wie full-deploy (voller Checkout, gleiche Befehle wie actions/checkout@v4)
sparse_checkout() {
  cd "$RUN" && { [ -d .git ] || G init -q .; }
  G remote remove origin 2>/dev/null; G remote add origin "$SRC"
  G config --local core.sparsecheckout true
  printf 'nginx.conf\n' > .git/info/sparse-checkout
  G fetch -q --no-tags --depth=1 origin "+$1:refs/remotes/origin/main" && G checkout -q --force -B main refs/remotes/origin/main
}
voller_checkout() {
  cd "$RUN" && G sparse-checkout disable 2>/dev/null
  G config --local --unset-all extensions.worktreeConfig 2>/dev/null
  G fetch -q --no-tags --depth=1 origin "+$1:refs/remotes/origin/main" && G checkout -q --force -B main refs/remotes/origin/main
}
sparse_checkout "$C1"
voller_checkout "$C2" || fail "voller Checkout schlug fehl"
[ "$(G -C "$RUN" rev-parse HEAD)" = "$C2" ] || fail "HEAD steht nicht auf dem zweiten Commit"
if [ -f "$RUN/Dockerfile" ]; then
  fail "diese git-Version stellt die Dateien selbst her, Ursache hier nicht nachstellbar (Test belegt nichts)"
else
  ok "ohne Leeren fehlt die Dockerfile nach dem vollen Checkout (Ursache belegt)"
fi

# Schritt aus nginx-config.yml: Arbeitsverzeichnis leeren, danach frischer Checkout
# Den echten run-Block des Workflows ausführen (nicht eine Abschrift)
ruby "$HERE/extract-step.rb" "$HERE/../.github/workflows/nginx-config.yml" nginx-config "Arbeitsverzeichnis leeren" > "$WORK/leeren.sh" || fail "Schritt nicht gefunden"
GITHUB_WORKSPACE="$RUN" bash "$WORK/leeren.sh" || fail "Schritt endet mit Fehler"
[ -z "$(ls -A "$RUN")" ] && ok "echter Workflow-Schritt leert das Verzeichnis vollständig" || fail "Verzeichnis nicht leer"
( cd "$RUN" && G init -q . && G remote add origin "$SRC" && G fetch -q --no-tags --depth=1 origin "+$C2:refs/remotes/origin/main" && G checkout -q --force -B main refs/remotes/origin/main )
if [ -f "$RUN/Dockerfile" ] && [ -f "$RUN/neu.txt" ]; then ok "nach Leeren und frischem Checkout sind alle Dateien da"; else fail "Dateien fehlen nach dem Leeren"; fi

WF="$HERE/../.github/workflows/nginx-config.yml"
if grep -q 'name: Arbeitsverzeichnis leeren' "$WF" && grep -A3 'name: Arbeitsverzeichnis leeren' "$WF" | grep -q 'if: always()'; then
  ok "nginx-config.yml leert das Verzeichnis bei jedem Ausgang"
else
  fail "nginx-config.yml hat den Schritt zum Leeren nicht (mit if: always())"
fi
# Der Schritt muss der letzte des Jobs sein (sonst löscht er den Upload-Ordner vor dem Upload)
LETZTER="$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0])["jobs"]["nginx-config"]["steps"].last["name"]' "$WF")"
case "$LETZTER" in Arbeitsverzeichnis\ leeren*) ok "Leeren ist der letzte Schritt des Jobs";; *) fail "letzter Schritt ist '$LETZTER'";; esac
echo "bestanden: $PASS, fehlgeschlagen: $FAIL"
[ "$FAIL" -eq 0 ]
