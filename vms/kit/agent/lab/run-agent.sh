#!/bin/bash
# run-agent.sh CMD...: run one command of the coding agent in a container, in the project.
# The agent needs git credentials, the cloud CLI and the docker CLI, so it gets the same
# environment as the developer.
DEV_HOME=/lab/devhome
exec docker run --rm -i --network host \
  -v "$DEV_HOME:/home/dev" -w /home/dev/project \
  -v "$DEV_HOME/.ssh/agent.sock:/ssh-agent" -e SSH_AUTH_SOCK=/ssh-agent \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --env-file "$DEV_HOME/.env" \
  python:3.12-alpine "$@"
