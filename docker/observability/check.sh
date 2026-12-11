#!/usr/bin/env bash
# Аргументы: команда docker compose со всеми файлами окружения и compose.
set -euo pipefail
compose=("$@")

promtool() { "${compose[@]}" exec -T prometheus promtool "$@"; }

wait_signal() {
  local expr="$1" output
  for _ in $(seq 1 30); do
    if output="$(promtool query instant http://127.0.0.1:9090 "$expr" 2>/dev/null)" \
      && grep -qF '=> 1 @' <<< "$output"; then
      printf '[ok] %s\n' "$expr"
      return
    fi
    sleep 2
  done
  printf '[FAIL] %s\n' "$expr" >&2
  return 1
}

promtool check config /etc/prometheus/prometheus.yml
promtool test rules /etc/prometheus/alerts.test.yml
wait_signal 'count(up{job="music-store"} == 1) == bool 2'
wait_signal 'count(music_store_database_ready{job="music-store"} == 1) == bool 2'
wait_signal 'count(music_store_http_requests_total{route="/health",status="200"}) == bool 2'
wait_signal 'count(music_store_sales_total{job="music-store"}) == bool 2'
wait_signal 'probe_success{job="edge"}'
wait_signal 'count(node_memory_MemAvailable_bytes{job="linux"}) == bool 1'
for _ in $(seq 1 30); do
  if "${compose[@]}" exec -T grafana wget -q -O /dev/null http://127.0.0.1:3000/api/health; then
    echo '[ok] Grafana API отвечает'
    exit 0
  fi
  sleep 2
done
echo '[FAIL] Grafana API не отвечает' >&2
exit 1
