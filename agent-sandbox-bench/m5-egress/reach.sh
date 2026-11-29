# shellcheck shell=sh
# Runs inside the sandbox: sh -s -- <url>... ; one line per URL with status, remote IP, time, curl exit.
for u in "$@"; do
  r=$(curl -sS -o /dev/null -w '%{http_code} %{remote_ip} %{time_total}s' --max-time 10 "$u" 2>/dev/null)
  e=$?
  echo "$u -> $r exit=$e"
done
