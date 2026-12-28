#!/usr/bin/env bash
# Staging-Prüfung OHNE GitHub Actions. Nur in einem isolierten Checkout ohne
# Zugangsdaten/Produktivdaten ausführen: Build- und Testcode ist ausführbarer Code.
# Läuft in der Claude-Session,
# auf dem PC oder auf dem 1blu-VPS. Regel: siehe CLAUDE.md, Abschnitt "Staging-Regel".
#
#   bash scripts/staging-pruefen.sh                 prüft den aktuellen Stand
#   bash scripts/staging-pruefen.sh --uebernehmen   prüft Branch staging und schiebt ihn
#                                                   bei Grün nach main/master (nur vorwärts)
#
# Prüft: Node-Projekte (install, build, test), Python (Syntax, pytest),
# Webseiten (alle HTML-Seiten laden), dazu scripts/staging-check.sh falls vorhanden.
set -uo pipefail
WURZEL=$(git rev-parse --show-toplevel) || exit 1
cd "$WURZEL" || exit 1
UEBERNEHMEN=0
case "$#:${1:-}" in
  0:) ;;
  1:--uebernehmen) UEBERNEHMEN=1 ;;
  *) echo "Verwendung: $0 [--uebernehmen]" >&2; exit 2 ;;
esac
command -v python3 >/dev/null || { echo "python3 fehlt" >&2; exit 1; }
VENV=""; SRV=""
cleanup() {
  if [ -n "$SRV" ]; then kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true; fi
  if [ -n "$VENV" ]; then rm -rf -- "$VENV"; fi
}
trap cleanup EXIT
FEHLER=0
rot() { echo "ROT: $*"; FEHLER=1; }
gruppe() { echo; echo "=== $* ==="; }

if [ $UEBERNEHMEN = 1 ]; then
  [ -z "${CI:-}" ] || { echo "Übernahme ist manuell; CI führt nur die Prüfung aus." >&2; exit 1; }
  BRANCH=$(git rev-parse --abbrev-ref HEAD) || exit 1
  [ "$BRANCH" = staging ] || { echo "Erst 'git checkout staging'."; exit 1; }
  STATUS=$(git status --porcelain) || exit 1
  [ -z "$STATUS" ] || { echo "Offene Änderungen: erst committen."; exit 1; }
  REMOTE_INFO=$(git remote show origin) || exit 1
  MAIN=$(printf '%s\n' "$REMOTE_INFO" | sed -n 's/.*HEAD branch: //p')
  case "$MAIN" in main|master) ;; *) echo "Standardbranch nicht eindeutig main/master: keine Übernahme." >&2; exit 1 ;; esac
  # Explicit tracking refs; a rejected fetch/rewind or missing branch blocks promotion.
  fetch_refs() { git fetch -q --no-tags origin "refs/heads/$MAIN:refs/remotes/origin/$MAIN" "refs/heads/staging:refs/remotes/origin/staging"; }
  fetch_refs || { echo "fetch fehlgeschlagen"; exit 1; }
  TESTED_HEAD=$(git rev-parse HEAD) || exit 1
  TESTED_STAGE=$(git rev-parse origin/staging) || exit 1
  TESTED_MAIN=$(git rev-parse "origin/$MAIN") || exit 1
  [ "$TESTED_HEAD" = "$TESTED_STAGE" ] || { echo "staging erst pushen (lokal != origin/staging)."; exit 1; }
  if ! git merge-base --is-ancestor "$TESTED_MAIN" "$TESTED_HEAD"; then
    echo "$MAIN enthält Änderungen, die in staging fehlen: 'git merge origin/$MAIN', pushen, erneut prüfen."
    echo "(Bei flachem Klon vorher: git fetch --deepen=200 origin $MAIN staging)"; exit 1
  fi
fi

# ---------- Node ----------
NODE_MARKER=$(find . -maxdepth 4 -name package.json -not -path '*/node_modules/*' -print -quit) || exit 1
if [ -n "$NODE_MARKER" ]; then
  command -v node >/dev/null || { rot "node fehlt"; exit 1; }
  ROOT_LIST=$(python3 - <<'PY'
import json, os
dirs = []
for base, subs, files in os.walk("."):
    subs[:] = [s for s in subs if s not in ("node_modules", ".git")]
    if base.count(os.sep) > 3: subs[:] = []; continue
    if "package.json" in files: dirs.append(os.path.normpath(base))
def ws(d):
    if os.path.exists(os.path.join(d, "pnpm-workspace.yaml")): return True
    try: return bool(json.load(open(os.path.join(d, "package.json"))).get("workspaces"))
    except Exception as exc: raise ValueError(f"Ungültiges package.json: {d}") from exc
wsr = [d for d in dirs if ws(d)]
for d in sorted(dirs):
    if any(d != w and (w == "." or d.startswith(w + os.sep)) for w in wsr): continue
    print(d)
PY
  ) || { rot "Node-Projekte nicht ermittelbar"; exit 1; }
  mapfile -t roots <<< "$ROOT_LIST"
  for dir in "${roots[@]}"; do
    [ -n "$dir" ] || continue
    gruppe "Node-Projekt $dir"
    cd "$WURZEL/$dir" || { rot "$dir: nicht erreichbar"; continue; }
    pmf=$(node -e "console.log((require('./package.json').packageManager||'').split('@')[0])") || { rot "$dir: ungültiges package.json"; continue; }
    declared=$(node -e "let s=require('./package.json').scripts||{}; console.log(['build','test','lint'].filter(k=>typeof s[k]==='string' && s[k] && !/no test specified/.test(s[k])).join(' '))") || { rot "$dir: Scripts nicht lesbar"; continue; }
    if [ -f bun.lock ] || [ -f bun.lockb ] || [ "$pmf" = bun ]; then
      PM=bun; command -v bun >/dev/null || { rot "$dir: bun fehlt"; continue; }
      bun install --frozen-lockfile --ignore-scripts || { rot "$dir: bun install"; continue; }
    elif [ -f pnpm-lock.yaml ] || [ -f pnpm-workspace.yaml ] || [ "$pmf" = pnpm ]; then
      PM=pnpm; command -v pnpm >/dev/null || { rot "$dir: pnpm fehlt"; continue; }
      $PM install --frozen-lockfile --ignore-scripts || { rot "$dir: pnpm install"; continue; }
    elif [ -f yarn.lock ] || [ "$pmf" = yarn ]; then
      PM=yarn; command -v yarn >/dev/null || { rot "$dir: yarn fehlt"; continue; }
      $PM install --frozen-lockfile --ignore-scripts || { rot "$dir: yarn install"; continue; }
    else
      PM=npm; npm ci --ignore-scripts --no-audit --no-fund || { rot "$dir: npm ci"; continue; }
    fi
    has() { [[ " $declared " == *" $1 "* ]]; }
    if has build; then $PM run build || rot "$dir: build"; fi
    if has test; then
      CI=true $PM run test || rot "$dir: Tests"
    fi
    if has lint; then $PM run lint || rot "$dir: Lint"; fi
  done
  cd "$WURZEL" || exit 1
fi

# ---------- Python ----------
PY_MARKER=$(find . -name '*.py' -not -path '*/node_modules/*' -not -path '*/.venv/*' -not -path '*/venv/*' -print -quit) || exit 1
if [ -n "$PY_MARKER" ]; then
  gruppe "Python: Syntax"
  python3 -m compileall -q -x '(node_modules|\.venv|venv|site-packages)' . >/dev/null || rot "Python-Syntaxfehler (python3 -m compileall -q . zeigt sie)"
  PY_LIST=$(python3 - <<'PY'
import os
marker = ("pyproject.toml", "setup.py", "setup.cfg", "pytest.ini", "requirements.txt")
kand = [x for x in sorted(os.listdir(".")) if os.path.isdir(x) and not x.startswith(".") and x != "node_modules"]
sub = ["./" + d for d in kand if any(os.path.exists(os.path.join(d, m)) for m in marker) and os.path.isdir(os.path.join(d, "tests"))]
root = any(os.path.isdir(t) for t in ("tests", "test")) or any(f.startswith("test_") and f.endswith(".py") for f in os.listdir("."))
print("\n".join(["."] if root else sub))
PY
  ) || { rot "Python-Projekte nicht ermittelbar"; exit 1; }
  mapfile -t projekte <<< "$PY_LIST"
  if [ -n "$PY_LIST" ]; then
    VENV=$(mktemp -d "${TMPDIR:-/tmp}/staging-venv.XXXXXXXX") || exit 1
    python3 -m venv "$VENV" || { rot "venv Erstellung fehlgeschlagen"; exit 1; }
    PY="$VENV/bin/python"; "$PY" -m pip install -q pytest || { rot "pytest Installation fehlgeschlagen"; exit 1; }
    for d in "${projekte[@]}"; do
      [ -n "$d" ] || continue
      gruppe "Python-Tests in $d"
      cd "$WURZEL/$d" || { rot "$d: nicht erreichbar"; continue; }
      REQ_LIST=$(find . -maxdepth 2 -name 'requirements*.txt' -not -path '*/node_modules/*') || { rot "Requirements nicht ermittelbar"; exit 1; }
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        "$PY" -m pip install -q -r "$f" || { rot "$f: Installation fehlgeschlagen"; exit 1; }
      done <<< "$REQ_LIST"
      if [ -f pyproject.toml ] || [ -f setup.py ]; then "$PY" -m pip install -q -e ".[dev,test]" || { rot "$d: Installation fehlgeschlagen"; exit 1; }; fi
      ziel=""; [ "$d" != "." ] && ziel=tests
      "$PY" -m pytest -q $ziel; rc=$?
      [ $rc -eq 0 ] || rot "Python-Tests in $d"
      cd "$WURZEL" || exit 1
    done
  fi
fi

# ---------- Webseiten ----------
for d in dist build out public _site site .; do
  [ -f "$d/index.html" ] || continue
  gruppe "Seiten laden aus $d"
  PORT=$(python3 -c "import socket;s=socket.socket();s.bind(('127.0.0.1',0));print(s.getsockname()[1])") || exit 1
  (cd "$d" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) & SRV=$!
  sleep 2
  kill -0 "$SRV" 2>/dev/null || { rot "Lokaler HTTP-Server nicht gestartet"; exit 1; }
  PAGES=$(cd "$d" && find . -maxdepth 3 -name '*.html' -not -path '*/node_modules/*') || exit 1
  [ -n "$PAGES" ] || { rot "Keine HTML-Seiten gefunden"; exit 1; }
  n=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel=${f#./}; c=$(curl -s --max-time 10 --noproxy '*' -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/$rel") || { rot "$rel nicht erreichbar"; continue; }
    n=$((n+1)); [ "$c" = 200 ] || rot "$rel lädt nicht ($c)"
    [ "$n" -lt 50 ] || break
  done <<< "$PAGES"
  kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true; SRV=""; echo "$n Seiten geprüft."
  break
done

# ---------- Repo-eigene Prüfung ----------
if [ -f scripts/staging-check.sh ]; then gruppe "scripts/staging-check.sh"; bash scripts/staging-check.sh || rot "staging-check.sh"; fi

echo
if [ $FEHLER = 0 ]; then
  echo "GRÜN: ausgeführte Prüfungen bestanden (keine Produktionsfreigabe)."
  if [ $UEBERNEHMEN = 1 ]; then
    fetch_refs || exit 1
    CURRENT_HEAD=$(git rev-parse HEAD) || exit 1
    CURRENT_STAGE=$(git rev-parse origin/staging) || exit 1
    CURRENT_MAIN=$(git rev-parse "origin/$MAIN") || exit 1
    CURRENT_STATUS=$(git status --porcelain --untracked-files=no) || exit 1
    [ "$CURRENT_HEAD" = "$TESTED_HEAD" ] || { echo "Lokaler Commit inzwischen geändert." >&2; exit 1; }
    [ "$CURRENT_STAGE" = "$TESTED_HEAD" ] || { echo "Remote staging inzwischen geändert." >&2; exit 1; }
    [ "$CURRENT_MAIN" = "$TESTED_MAIN" ] || { echo "Produktionsbranch inzwischen geändert." >&2; exit 1; }
    [ -z "$CURRENT_STATUS" ] || { echo "Getrackte Dateien während der Prüfung geändert." >&2; exit 1; }
    git merge-base --is-ancestor "$TESTED_MAIN" "$TESTED_HEAD" || exit 1
    # Normal, non-forced FF push only. Final ref checks are not an atomic
    # two-ref lease; concurrent moves after fetch cannot be excluded.
    echo "Getesteter Commit: $TESTED_HEAD; erwarteter $MAIN: $TESTED_MAIN"
    git push origin "$TESTED_HEAD:refs/heads/$MAIN" || exit 1
    echo "staging wurde nach $MAIN übernommen (Vercel/1blu liefern von dort aus)."
  fi
  exit 0
fi
echo "ROT: nicht übernehmen. Fehler beheben und erneut prüfen."
exit 1
