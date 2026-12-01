#!/bin/bash
# run-agent.sh CMD...: run one command of the coding agent in a throw-away container, in the
# project. The container sees the project and nothing else of yours.
set -euo pipefail
PROJECT=/lab/devhome/project
exec docker run --rm -i \
  --network none \
  --user "$(id -u):$(id -g)" \
  --read-only --tmpfs /tmp:rw,nosuid,nodev,size=64m \
  --cap-drop ALL --security-opt no-new-privileges \
  --pids-limit 256 --memory 512m \
  -e HOME=/tmp \
  -v "$PROJECT:/work" -w /work \
  python:3.12-alpine "$@"
