#!/bin/bash
# Run the app's self-test without touching the real library or the screen's front:
#   tools/autoteste.sh ui   [none|movie|series|marks]   [segundos-em-espera]
#   tools/autoteste.sh play <magnet> <imdb> [segundos-em-espera]
# Data goes to a scratch folder that is removed at the end. Prints the report
# (JSON) and, when a hold is asked, captures the window half-way to
# $PT_SHOT (default: <scratch>/janela.png, copied to ./capturas/ when CAPTURAS=1).
set -u
cd "$(dirname "$0")/.."
BIN="${PT_BIN:-.build/debug/PopcornTime}"
SCRATCH="${HOME}/.hermes/profiles/mac/cache/scratch/pt-autoteste-$$"
[ -d "${HOME}/.hermes/profiles/mac/cache/scratch" ] || SCRATCH="$(mktemp -d)/pt-autoteste"
mkdir -p "$SCRATCH"
REPORT="$SCRATCH/relatorio.json"
SHOT="${PT_SHOT:-$SCRATCH/janela.png}"
scenario="${1:-ui}"
front_before="$(osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null)"

export PT_DATA_DIR="$SCRATCH/dados" PT_BG=1 PT_MUTE=1 PT_REPORT="$REPORT" PT_AUTOTEST="$scenario"
if [ "$scenario" = "play" ]; then
  export PT_MAGNET="$2" PT_IMDB="${3:-tt0000000}" PT_HOLD="${4:-0}" PT_SUB_FILE=1
  [ -n "${PT_TITLE:-}" ] && export PT_TITLE
else
  export PT_OPEN="${2:-none}" PT_HOLD="${3:-0}"
fi

"$BIN" > "$SCRATCH/saida.txt" 2>&1 &
APP=$!
# capture the window once the scenario says it is holding
if [ "${PT_HOLD:-0}" != "0" ]; then
  for _ in $(seq 1 600); do
    kill -0 $APP 2>/dev/null || break
    if grep -q '"holding"' "$REPORT" 2>/dev/null; then
      sleep "${PT_SHOT_AFTER:-3}"
      WIN="$(python3 -c "import json;print(json.load(open('$REPORT')).get('window',''))" 2>/dev/null)"
      [ -n "$WIN" ] && screencapture -x -o -l "$WIN" "$SHOT" 2>"$SCRATCH/captura.err"
      break
    fi
    sleep 0.5
  done
fi
wait $APP
echo "saida=$?"
front_after="$(osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null)"
echo "frente antes=[$front_before] depois=[$front_after]"
cat "$REPORT" 2>/dev/null || { echo "sem relatório"; tail -20 "$SCRATCH/saida.txt"; }
grep -v -E "^$" "$SCRATCH/saida.txt" | tail -${PT_TAIL:-6}
if [ -f "$SHOT" ]; then
  if [ -n "${CAPTURA:-}" ]; then mkdir -p "$(dirname "$CAPTURA")" && cp "$SHOT" "$CAPTURA" && echo "captura: $CAPTURA"; fi
else
  [ "${PT_HOLD:-0}" != "0" ] && { echo "sem captura:"; cat "$SCRATCH/captura.err" 2>/dev/null; }
fi
pgrep -fl "popcorntime-engine --cache $SCRATCH" >/dev/null && echo "AVISO: motor ainda vivo" || true
rm -rf "$SCRATCH"
