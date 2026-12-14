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

# nginx only proxies to the railsserver and the websocket server, so it must not be able
#   to connect to any datastore.
check_nginx_isolated_from_datastores() {
  print_heading "Check that nginx cannot connect to the datastores…"

  # Positive control: the probe itself works, so the failures below mean isolation.
  zammad_container_can_connect zammad-nginx zammad-railsserver "${ZAMMAD_RAILSSERVER_PORT:-3000}"

  for target in zammad-postgresql:5432 zammad-redis:6379 zammad-memcached:11211 zammad-elasticsearch:9200
  do
    if zammad_container_can_connect zammad-nginx "${target%:*}" "${target#*:}"
    then
      echo "nginx can connect to $target"
      exit 1
    fi
  done

  print_heading "nginx cannot connect to the datastores :)"
}

# An address outside the stack, used as the target of the internet checks. An IP address
#   rather than a name, so that the checks test the route and not only the DNS lookup.
INTERNET_PROBE_HOST=1.1.1.1
INTERNET_PROBE_PORT=443

# The datastores sit on the internal network only, which has no route to the internet.
check_datastores_have_no_internet() {
  print_heading "Check that the datastores cannot reach the internet…"

  # The datastore images have nc, but not all of them have bash.
  for target in zammad-postgresql:5432 zammad-redis:6379 zammad-memcached:11211 zammad-elasticsearch:9200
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

# nginx must not receive the datastore settings. The Zammad image defines defaults for
#   some of them in its own ENV, so this checks what Compose passes rather than the
#   environment inside the container.
check_nginx_receives_no_datastore_settings() {
  print_heading "Check that nginx receives no datastore settings…"

  nginx_environment=$(docker compose config zammad-nginx \
    | sed -n '/^  zammad-nginx:/,/^  [a-z]/p' | sed -n '/^    environment:/,/^    [a-z]/p')
  echo "$nginx_environment"

  # Control: the environment of nginx was found at all.
  echo "$nginx_environment" | grep -Eq '^ +TZ:'

  if echo "$nginx_environment" | grep -E '^ +(POSTGRESQL_[A-Z_]*|REDIS_[A-Z_]*|MEMCACHE_SERVERS|ELASTICSEARCH_[A-Z_]*|S3_URL):'
  then
    exit 1
  fi

  print_heading "nginx receives no datastore settings :)"
}
