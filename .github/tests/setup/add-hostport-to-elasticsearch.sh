#!/bin/sh

set -o errexit

# Use the default, so that the test covers the binding users get without configuration.
docker compose -f docker-compose.yml -f scenarios/add-hostport-to-elasticsearch.yml up --detach
