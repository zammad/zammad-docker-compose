#!/bin/sh

# shellcheck source=/dev/null
. "$(dirname "$0")/include/functions.sh"

check_stack_start

check_database_role_is_unprivileged

check_nginx_isolated_from_datastores

check_nginx_receives_no_datastore_settings
check_reverse_proxy_settings_reach_nginx_only

print_heading "Check that PostgreSQL defaults to 200 connections…"
postgresql_superuser_query "SHOW max_connections" | grep -x 200
print_heading "PostgreSQL allows 200 connections :)"

# Checking for external connectivity may not always be possible, e.g. in GitLab CI.
if [ -z "$DISABLE_EXTERNAL_TESTS" ]
then
  print_heading "Check external connectivity on exposed port…"
  curl http://localhost:8080 | grep "Zammad"
  print_heading "Zammad is available via external port :)"

  check_datastores_have_no_internet

  check_railsserver_has_internet
fi

print_heading "Check if elasticsearch index is present…"
railsserver_run_command bundle exec rails r "SearchIndexBackend.index_exists?('Ticket') || exit(1)"
print_heading "Elasticsearch index is present :)"

print_heading "Check that translations are present…"
railsserver_run_command bundle exec rails r "Translation.any? || exit(1)"
print_heading "Translations are present :)"

print_heading "Execute autowizard…"
railsserver_run_command bundle exec rake zammad:setup:auto_wizard
print_heading "Autowizard executed successfully :)"

print_heading "Check DB for AutoWizard user"
railsserver_run_command bundle exec rails r "p User.find_by(email: 'info@zammad.org')" | grep 'info@zammad.org'
print_heading "Check DB for AutoWizard user successful :)"

print_heading "Fill DB with some random data"
railsserver_run_command bundle exec rails r "FillDb.load(agents: 1,customers: 1,groups: 1,organizations: 1,overviews: 1,tickets: 1)"
print_heading "DB fill successful :)"

print_heading "Check if the Zammad user can write to FS storage"
railsserver_run_command touch storage/test.txt
print_heading "Storage write successful :)"

print_heading "Check if the Zammad user can write /tmp"
railsserver_run_command touch tmp/test.txt
print_heading "Tmp write successful :)"
