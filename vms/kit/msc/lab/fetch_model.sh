#!/bin/bash
# fetch_model.sh NAME: download a model from the mirror into /lab/models
set -e
curl -fsS -o "/lab/models/$1" "http://127.0.0.1:8088/$1"
