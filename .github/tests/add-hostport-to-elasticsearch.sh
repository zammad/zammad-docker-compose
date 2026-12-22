#!/bin/sh

# shellcheck source=/dev/null
. "$(dirname "$0")/include/functions.sh"

check_stack_start

print_heading "check that the hostport is bound to localhost by default"
docker inspect --format '{{json .HostConfig.PortBindings}}' zammad-docker-compose-zammad-elasticsearch-1 \
  | grep -F '"9200/tcp":[{"HostIp":"127.0.0.1","HostPort":"9200"}]'
print_heading "Success - hostport is bound to localhost"

# Checking for external connectivity may not always be possible, e.g. in GitLab CI.
if [ -z "$DISABLE_EXTERNAL_TESTS" ]
then
  print_heading "check that elasticsearch answers on the hostport"
  curl --silent --fail http://127.0.0.1:9200 | grep '"cluster_name"'
  print_heading "Success - elasticsearch answers on the hostport"
fi

# Print the port binding that Compose resolves for a given ELASTICSEARCH_EXPOSE_HTTP_PORT.
resolved_ports() {
  ELASTICSEARCH_EXPOSE_HTTP_PORT="$1" \
    docker compose -f docker-compose.yml -f scenarios/add-hostport-to-elasticsearch.yml \
      config zammad-elasticsearch | sed -n '/^    ports:/,/^ \{0,4\}[a-z]/p'
}

print_heading "check that an address in ELASTICSEARCH_EXPOSE_HTTP_PORT binds wider"
ports=$(resolved_ports 0.0.0.0:9201)
echo "$ports"
echo "$ports" | grep -Eq '^ +host_ip: "?0\.0\.0\.0"?$'
echo "$ports" | grep -Eq '^ +published: "?9201"?$'
print_heading "Success - the binding is configurable"

print_heading "check that a port without an address binds all interfaces"
ports=$(resolved_ports 9201)
echo "$ports"
echo "$ports" | grep -Eq '^ +published: "?9201"?$'
echo "$ports" | grep -q 'host_ip:' && exit 1
print_heading "Success - a port without an address binds all interfaces"
