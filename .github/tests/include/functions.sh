#!/bin/sh

set -o errexit

start_stack_logs_capture() {
  # Send the logs of the active stack to STDOUT for debugging.
  # This will be active until the stack gets stopped.
  docker compose logs --timestamps --follow &
}

# Print empty lines before and after the heading to find it between the logs.
print_heading() {
  echo ">"
  echo "> $1"
  echo ">"
}

# Run commands in the zammad-railsserver container in a way that also allows the rails stack to start.
railsserver_run_command() {
  docker compose exec --env=AUTOWIZARD_RELATIVE_PATH=tmp/auto_wizard.json --env=DATABASE_URL=postgres://zammad:zammad@zammad-postgresql:5432/zammad_production zammad-railsserver "$@"
}

# Run a query as the administrative superuser of the database container. The query is
#   piped in, so that its quoting survives, and the name of the role that Zammad uses
#   is available to it as the psql variable ':role'.
postgresql_superuser_query() {
  echo "$1" | docker compose exec --no-TTY zammad-postgresql \
    sh -c 'psql --variable ON_ERROR_STOP=1 --tuples-only --no-align \
                --username "$POSTGRES_USER" --variable role="$ZAMMAD_DB_USER"'
}

# Verify that the role Zammad connects with holds none of the privileges that would
#   allow it to read or write files on the database server, or to escalate itself.
check_database_role_is_unprivileged() {
  print_heading "Check that the Zammad database role is unprivileged…"

  postgresql_superuser_query "SELECT rolsuper OR rolcreatedb OR rolcreaterole
                                     OR rolreplication OR rolbypassrls
                              FROM pg_roles WHERE rolname = :'role'" | grep -x f

  postgresql_superuser_query "SELECT bool_or(pg_has_role(:'role', oid, 'USAGE'))
                              FROM pg_roles
                              WHERE rolname IN ('pg_read_server_files',
                                                'pg_write_server_files',
                                                'pg_execute_server_program')" | grep -x f

  print_heading "The Zammad database role is unprivileged :)"
}

check_stack_start() {
  start_stack_logs_capture
  print_heading "wait for zammad to be ready…"
  docker compose wait zammad-init
  docker compose exec zammad-nginx bash -c "curl --retry 30 --retry-delay 1 --retry-connrefused http://localhost:8080 | grep 'Zammad'"
  print_heading "Success - Zammad is up :)"
}

# A connection attempt from a Zammad container, which has bash but no nc. Fails on an
#   unresolvable name, a refused connection and a timeout alike.
zammad_container_can_connect() {
  docker compose exec --no-TTY "$1" timeout 5 bash -c "echo > /dev/tcp/$2/$3" > /dev/null 2>&1
}

# The datastores on the internal network, as service:port. The isolation checks below
#   loop over this list.
DATASTORE_TARGETS="zammad-postgresql:5432 zammad-redis:6379 zammad-memcached:11211 zammad-elasticsearch:9200"

# An address outside the stack, used as the target of the internet checks. An IP address
#   rather than a name, so that the checks test the route and not only the DNS lookup.
INTERNET_PROBE_HOST=1.1.1.1
INTERNET_PROBE_PORT=443

# nginx only proxies to the railsserver and the websocket server, so it must not be able
#   to connect to any datastore.
check_nginx_isolated_from_datastores() {
  print_heading "Check that nginx cannot connect to the datastores…"

  # Positive control: the probe itself works, so the failures below mean isolation.
  zammad_container_can_connect zammad-nginx zammad-railsserver "${ZAMMAD_RAILSSERVER_PORT:-3000}"

  for target in $DATASTORE_TARGETS
  do
    if zammad_container_can_connect zammad-nginx "${target%:*}" "${target#*:}"
    then
      echo "nginx can connect to $target"
      exit 1
    fi
  done

  print_heading "nginx cannot connect to the datastores :)"
}

# The datastores sit on the internal network only, which has no route to the internet.
check_datastores_have_no_internet() {
  print_heading "Check that the datastores cannot reach the internet…"

  # The datastore images have nc, but not all of them have bash.
  for target in $DATASTORE_TARGETS
  do
    service="${target%:*}"

    # Positive control: the probe works in this container, so the failure below means
    #   that there is no route, not that nc or timeout is missing.
    docker compose exec --no-TTY "$service" timeout 5 nc -z -w 3 127.0.0.1 "${target#*:}"

    if docker compose exec --no-TTY "$service" \
         timeout 5 nc -z -w 3 "$INTERNET_PROBE_HOST" "$INTERNET_PROBE_PORT" > /dev/null 2>&1
    then
      echo "$service can reach the internet"
      exit 1
    fi
  done

  print_heading "The datastores cannot reach the internet :)"
}

# The application containers keep their internet access for mail, webhooks, AI and LDAP.
#   This also shows that the target of the check above is reachable at all.
check_railsserver_has_internet() {
  print_heading "Check that the railsserver can reach the internet…"

  # A few attempts, so that a single lost connection does not fail the build.
  attempt=1
  until zammad_container_can_connect zammad-railsserver "$INTERNET_PROBE_HOST" "$INTERNET_PROBE_PORT"
  do
    if [ "$attempt" -ge 3 ]
    then
      echo "The railsserver cannot reach the internet"
      exit 1
    fi
    attempt=$((attempt + 1))
    sleep 2
  done
  print_heading "The railsserver can reach the internet :)"
}

# The environment that Compose passes to a service, one "KEY: value" line each. Unset
#   variables are listed as well, with the value null. The Zammad image defines defaults
#   for some settings in its own ENV, so the checks below use this rather than the
#   environment inside the container.
compose_service_environment() {
  environment=$(docker compose config "$1" \
    | sed -n "/^  $1:/,/^  [a-z]/p" | sed -n '/^    environment:/,/^    [a-z]/p')

  # Control: the environment of the service was found at all. Every Zammad service sets TZ.
  if ! echo "$environment" | grep -Eq '^ +TZ:'
  then
    echo "No environment found for $1" >&2
    return 1
  fi

  echo "$environment"
}

# nginx must not receive the datastore settings.
check_nginx_receives_no_datastore_settings() {
  print_heading "Check that nginx receives no datastore settings…"

  nginx_environment=$(compose_service_environment zammad-nginx)
  echo "$nginx_environment"

  if echo "$nginx_environment" | grep -E '^ +(POSTGRESQL_[A-Z_]*|REDIS_[A-Z_]*|MEMCACHE_SERVERS|ELASTICSEARCH_[A-Z_]*|S3_URL):'
  then
    exit 1
  fi

  print_heading "nginx receives no datastore settings :)"
}

# The nginx and reverse proxy settings go to nginx only. Passed to every application
#   container, VIRTUAL_HOST made nginx-proxy register all of them as upstreams.
check_reverse_proxy_settings_reach_nginx_only() {
  print_heading "Check that only nginx receives the nginx and reverse proxy settings…"

  # The railsserver stands in for every service of the shared environment.
  railsserver_environment=$(compose_service_environment zammad-railsserver)
  if echo "$railsserver_environment" | grep -E '^ +(NGINX_[A-Z_]*|VIRTUAL_[A-Z_]*|LETSENCRYPT_[A-Z_]*):'
  then
    echo "The railsserver receives nginx or reverse proxy settings"
    exit 1
  fi

  nginx_environment=$(compose_service_environment zammad-nginx)
  for key in NGINX_PORT VIRTUAL_HOST
  do
    if ! echo "$nginx_environment" | grep -Eq "^ +$key:"
    then
      echo "nginx does not receive $key"
      exit 1
    fi
  done

  print_heading "Only nginx receives the nginx and reverse proxy settings :)"
}
