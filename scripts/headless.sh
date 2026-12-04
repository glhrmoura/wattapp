#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

LABEL=com.glhrmoura.wattapp-headless
DATA="${WATTAPP_HEADLESS_DATA:-$HOME/Library/Application Support/WattApp Headless}"
ADDR="${WATTAPP_HEADLESS_ADDR:-127.0.0.1:8484}"
BIN="$DATA/wattapp-headless"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
URL="http://$ADDR"

build() {
  mkdir -p "$DATA"
  chmod 700 "$DATA"
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
  (cd bridge && CGO_ENABLED=1 go build -trimpath -ldflags "-s -w" -o "$BIN.new" .)
  mv "$BIN.new" "$BIN"
  codesign --force --sign - "$BIN" >/dev/null 2>&1 || true
}

write_plist() {
  mkdir -p "$(dirname "$PLIST")"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
    <string>serve</string>
    <string>--data</string>
    <string>$DATA</string>
    <string>--addr</string>
    <string>$ADDR</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>StandardOutPath</key><string>$DATA/headless.log</string>
  <key>StandardErrorPath</key><string>$DATA/headless.log</string>
</dict>
</plist>
PLIST
}

restart() {
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  for _ in {1..50}; do
    curl -sf "$URL/health" >/dev/null && return 0
    sleep 0.2
  done
  echo "server did not start, see $DATA/headless.log" >&2
  return 1
}

register_mcp() {
  local token
  token="$(cat "$DATA/token")"
  command claude mcp remove --scope user wattapp >/dev/null 2>&1 || true
  command claude mcp add --transport http --scope user wattapp "$URL/mcp" --header "Authorization: Bearer $token"
}

case "${1:-}" in
  install)
    build
    write_plist
    restart
    register_mcp
    echo "running at $URL (data: $DATA)"
    ;;
  update)
    build
    restart
    echo "updated and restarted"
    ;;
  start)
    restart
    ;;
  stop)
    launchctl bootout "gui/$(id -u)/$LABEL"
    ;;
  status)
    curl -s -H "Authorization: Bearer $(cat "$DATA/token")" "$URL/status"
    echo
    ;;
  pair)
    curl -s -H "Authorization: Bearer $(cat "$DATA/token")" -H "Content-Type: application/json" -X POST "$URL/pair" -d "{\"phone\":\"${2:?usage: headless.sh pair <phone with country code>}\"}"
    echo
    ;;
  token)
    cat "$DATA/token"
    ;;
  logs)
    tail -f "$DATA/headless.log"
    ;;
  uninstall)
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    rm -f "$PLIST"
    rm -rf "$DATA/WattApp Headless.app"
    command claude mcp remove --scope user wattapp >/dev/null 2>&1 || true
    echo "stopped and removed; session data kept in $DATA"
    ;;
  *)
    echo "usage: scripts/headless.sh install|update|start|stop|status|pair <phone>|token|logs|uninstall" >&2
    exit 2
    ;;
esac
