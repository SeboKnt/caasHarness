#!/usr/bin/env bash
# Keep local (private) proxies to the AI Lab Cloud Run services alive.
# gcloud run services proxy issues a 1-hour identity token, so watch mode
# restarts the proxies before the token expires.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-project-ecf5ff03-f941-4f63-a23}"
REGION="${REGION:-europe-west3}"
TARGETS=(
  "ai-lab-dev-freellmapi:8080"
  "ai-lab-dev-dispatcher:8081"
  "monkeytogetherstrong:8082"
)
REFRESH_SECONDS="${REFRESH_SECONDS:-3000}"

stop() {
  for target in "${TARGETS[@]}"; do
    local port="${target##*:}"
    pkill -f "cloud-run-proxy .*-bind 127.0.0.1:${port}( |$)" 2>/dev/null || true
  done
  sleep 1
}

start() {
  for target in "${TARGETS[@]}"; do
    local service="${target%%:*}"
    local port="${target##*:}"
    if lsof -nP -iTCP:"${port}" -sTCP:LISTEN >/dev/null 2>&1; then
      continue
    fi
    nohup gcloud run services proxy "${service}" \
      --project "${PROJECT_ID}" --region "${REGION}" \
      --port "${port}" --quiet >"/tmp/ai-lab-proxy-${port}.log" 2>&1 &
  done
}

status() {
  for target in "${TARGETS[@]}"; do
    local service="${target%%:*}"
    local port="${target##*:}"
    printf '%-32s :%s -> ' "${service}" "${port}"
    local code
    code="$(curl -sS -o /dev/null -m 30 -w '%{http_code}' "http://127.0.0.1:${port}/" 2>/dev/null || echo "down")"
    if [[ "${code}" == "404" ]]; then
      code="$(curl -sS -o /dev/null -m 30 -w '%{http_code}' "http://127.0.0.1:${port}/health" 2>/dev/null || echo "404")"
    fi
    echo "${code}"
  done
}

watch() {
  trap 'stop; exit 0' INT TERM
  while true; do
    stop
    start
    sleep "${REFRESH_SECONDS}"
  done
}

case "${1:-status}" in
  start) start ;;
  stop) stop ;;
  restart) stop; start ;;
  status) status ;;
  watch) watch ;;
  *)
    echo "Usage: $0 {start|stop|restart|status|watch}" >&2
    exit 64
    ;;
esac
