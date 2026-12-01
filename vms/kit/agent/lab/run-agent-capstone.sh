#!/bin/bash
# run-agent.sh start|stop: the coding agent's sandbox, a long-running container kl-agent.
case ${1:-} in
start)
  docker rm -f kl-agent >/dev/null 2>&1
  docker run -d --name kl-agent --network host \
    -v /lab/devhome:/home/dev -v /lab/project:/work -w /work \
    --env-file /lab/devhome/.env \
    python:3.12-alpine sleep infinity >/dev/null ;;
stop)
  docker rm -f kl-agent >/dev/null 2>&1 ;;
esac
