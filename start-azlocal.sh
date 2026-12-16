#!/usr/bin/env bash
# =====================================================================
#  azlocal - levanta el dashboard local (server.ps1) en Linux y macOS
#
#  Uso:
#    ./start-azlocal.sh                  puerto 8080 + abre el navegador
#    ./start-azlocal.sh 9000             puerto 9000
#    ./start-azlocal.sh 9000 nobrowser   sin abrir el navegador
#
#  Requisitos: PowerShell 7 (pwsh) y 'az login' hecho previamente.
# =====================================================================

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${1:-8080}"

case "$PORT" in
    ''|*[!0-9]*)
        echo "Puerto invalido: '$PORT'. Uso: ./start-azlocal.sh [puerto] [nobrowser]"
        exit 1
        ;;
esac

if [ ! -f "$ROOT/server.ps1" ]; then
    echo "No se encontro server.ps1 junto a este script."
    echo "Ruta esperada: $ROOT/server.ps1"
    exit 1
fi

if ! command -v pwsh >/dev/null 2>&1; then
    echo "No se encontro 'pwsh' (PowerShell 7) en el PATH."
    echo "  macOS: brew install powershell/tap/powershell"
    echo "  Linux: https://aka.ms/powershell-linux"
    exit 1
fi

# Aviso temprano: sin la CLI de Azure el server arranca igual, pero los
# endpoints /api/* responden ok:false.
command -v az >/dev/null 2>&1 || echo "[aviso] No se encontro 'az' en el PATH."

echo
echo "  azlocal  |  http://localhost:$PORT/"
echo "  Motor    |  pwsh"
echo "  Ctrl+C para detener."
echo

if [ "${2:-}" != "nobrowser" ]; then
    OPENER=""
    if [ "$(uname -s)" = "Darwin" ]; then
        OPENER="open"
    elif command -v xdg-open >/dev/null 2>&1; then
        OPENER="xdg-open"
    elif command -v wslview >/dev/null 2>&1; then
        OPENER="wslview"
    fi
    if [ -n "$OPENER" ]; then
        ( sleep 2; "$OPENER" "http://localhost:$PORT/" >/dev/null 2>&1 ) &
    else
        echo "[aviso] No se encontro como abrir el navegador; abre http://localhost:$PORT/ a mano."
    fi
fi

pwsh -NoLogo -NoProfile -File "$ROOT/server.ps1" -Port "$PORT"
CODE=$?

if [ "$CODE" -ne 0 ]; then
    echo
    echo "  El servidor termino con codigo $CODE."
    echo
fi

exit "$CODE"
