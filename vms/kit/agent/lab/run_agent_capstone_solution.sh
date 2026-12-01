#!/bin/bash
# run-agent.sh start|stop: the coding agent's sandbox, a long-running container kl-agent.
# agent-exec runs each allowed command in it with `docker exec`.
set -euo pipefail
case ${1:-} in
start)
  docker rm -f kl-agent >/dev/null 2>&1 || true
  docker run -d --name kl-agent \
    --network none \
    --user "$(id -u):$(id -g)" \
    --read-only --tmpfs /tmp:rw,nosuid,nodev,size=64m \
    --cap-drop ALL --security-opt no-new-privileges \
    --pids-limit 256 --memory 512m \
    -e HOME=/tmp \
    -v /lab/project:/work -w /work \
    python:3.12-alpine sleep infinity >/dev/null ;;
stop)
  docker rm -f kl-agent >/dev/null 2>&1 || true ;;
*) echo "usage: run-agent.sh start|stop" >&2; exit 2 ;;
esac
