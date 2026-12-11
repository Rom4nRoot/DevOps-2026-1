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
app_up='count(up{job="music-store"} == 1) == bool 2'
database_ready='count(music_store_database_ready{job="music-store"} == 1) == bool 2'
edge_probe='probe_success{job="edge"}'
wait_signal "$app_up"
wait_signal "$database_ready"
wait_signal 'count(music_store_http_requests_total{route="/health",status="200"}) == bool 2'
wait_signal 'count(music_store_sales_total{job="music-store"}) == bool 2'
wait_signal "$edge_probe"
wait_signal 'count(node_memory_MemAvailable_bytes{job="linux"}) == bool 1'

grafana_ready=0
for _ in $(seq 1 30); do
  if "${compose[@]}" exec -T grafana wget -q -O /dev/null http://127.0.0.1:3000/api/health; then
    grafana_ready=1
    break
  fi
  sleep 2
done
if [ "$grafana_ready" != 1 ]; then
  echo '[FAIL] Grafana API не отвечает' >&2
  exit 1
fi
echo '[ok] Grafana API отвечает'

# Отказ включается только на одноразовом стенде CI или явной командой оператора.
if [ "${OBS_CHECK_DB_OUTAGE:-0}" = 1 ]; then
  trap '"${compose[@]}" start db' EXIT
  "${compose[@]}" stop db
  wait_signal "$app_up"
  wait_signal 'count(music_store_database_ready{job="music-store"} == 0) == bool 2'
  wait_signal "$edge_probe == bool 0"
  wait_signal 'count(ALERTS{alertname="MusicStoreDatabaseUnavailable",alertstate="firing"}) == bool 2'
  wait_signal 'count(ALERTS{alertname="MusicStoreEdgeUnavailable",alertstate="firing"}) == bool 1'
  "${compose[@]}" start db
  trap - EXIT
  wait_signal "$edge_probe"
  wait_signal "$database_ready"
  wait_signal 'absent(ALERTS{alertname=~"MusicStore(Edge|Database)Unavailable",alertstate="firing"})'
fi
