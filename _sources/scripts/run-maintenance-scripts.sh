#!/bin/bash

sleep 0.02
printf "\n\n===== run-maintenance-scripts.sh =====\n\n\n"

set -x

. /functions.sh

# `set -x` echoes every expanded command, which would print the DB password to
# the container logs. Suppress tracing around any command that reads or uses it.
hide_secrets() { case "$-" in *x*) _trace_on=1; { set +x; } 2>/dev/null;; *) _trace_on=;; esac; }
show_secrets() { [ -n "$_trace_on" ] && set -x; return 0; }

hide_secrets
WG_DB_TYPE=$(get_mediawiki_db_var wgDBtype)
WG_DB_SERVER=$(get_mediawiki_db_var wgDBserver)
WG_DB_USER=$(get_mediawiki_db_var wgDBuser)
WG_DB_PASSWORD=$(get_mediawiki_db_var wgDBpassword)
show_secrets

waitdatabase() {
    if [ -n "$db_started" ]; then
        return 0; # already started
    fi

    if [ "$WG_DB_TYPE" = "sqlite" ]; then
        echo >&2 "SQLite database used"
        db_started="3"
        return 0
    fi

    if [ "$WG_DB_TYPE" != "mysql" ]; then
        if [ -z "$WG_DB_TYPE" ] && isTrue "$USE_EXTERNAL_DB"; then
            echo >&2 "LocalSettings.php not yet generated — install.php may still be running. Retrying..."
            for i in {1..31}; do
                sleep 2
                WG_DB_TYPE=$(get_mediawiki_db_var wgDBtype)
                if [ "$WG_DB_TYPE" = "mysql" ]; then
                    echo >&2 "Database type detected after ${i} attempt(s)."
                    # LocalSettings.php now exists; the DB vars snapshotted at
                    # script start were empty, so reload the rest to match.
                    hide_secrets
                    WG_DB_SERVER=$(get_mediawiki_db_var wgDBserver)
                    WG_DB_USER=$(get_mediawiki_db_var wgDBuser)
                    WG_DB_PASSWORD=$(get_mediawiki_db_var wgDBpassword)
                    show_secrets
                    break
                fi
                echo >&2 "Waiting for LocalSettings.php (attempt $i/31)..."
            done
        fi
        if [ "$WG_DB_TYPE" != "mysql" ]; then
            echo >&2 "Could not get a supported wgDBtype (mysql or sqlite). The settings returned:"
            echo >&2 "${WG_DB_TYPE:-(nothing)}"
            return 1
        fi
    fi

    if isFalse "$USE_EXTERNAL_DB"; then
      echo >&2 "Waiting for database to start"
      if [[ "$WG_DB_SERVER" == *:* ]]; then
       DB_SERVER_WITH_PORT="$WG_DB_SERVER"
      else
        DB_SERVER_WITH_PORT="$WG_DB_SERVER:${MYSQL_PORT:-3306}"
      fi
      /wait-for-it.sh -t 86400 "$DB_SERVER_WITH_PORT"
  
      hide_secrets
      mysql=( mysql -h "$WG_DB_SERVER" -u"$WG_DB_USER" -p"$WG_DB_PASSWORD" )

      for i in {60..0}; do
          if echo 'SELECT 1' | "${mysql[@]}" &> /dev/null; then
              db_started="1"
              break
          fi
          echo >&2 'Waiting for database to start...'
          sleep 1
      done
      show_secrets
      if [ -z "$db_started" ]; then
          echo >&2 'Could not connect to the database.'
          return 1
      fi
      echo >&2 'Successfully connected to the database.'
      return 0
    fi
}

# Succeeds only when the server reports that the wiki's database does not
# exist. Any other outcome, including a failed lookup or connection, lets the
# update run.
wiki_database_missing() {
    local db_name output status
    [ "$WG_DB_TYPE" = "mysql" ] || return 1
    db_name=$(php /getMediawikiSettings.php --variable=wgDBname --wiki="$1") || return 1
    [ -n "$db_name" ] || return 1
    output=$(db_mysql -e 'SELECT 1' "$db_name" 2>&1)
    status=$?
    [ "$status" -ne 0 ] && [[ "$output" == *"ERROR 1049"* ]]
}

# Run the mysql client against the database server, passing on its arguments.
db_mysql() {
    local db_host db_port status
    db_host="$WG_DB_SERVER"
    db_port="${MYSQL_PORT:-3306}"
    if [[ "$db_host" == *:* ]]; then
        db_port="${db_host##*:}"
        db_host="${db_host%:*}"
    fi
    hide_secrets
    mysql -h "$db_host" -P "$db_port" -u"$WG_DB_USER" -p"$WG_DB_PASSWORD" "$@"
    status=$?
    show_secrets
    return $status
}

# Whether Semantic MediaWiki's tables exist in a wiki's database: succeeds if
# they do, returns 1 if they do not, and 2 if it cannot tell (no MySQL, or a
# failed lookup). $1 is the wiki ID, or empty for a single wiki.
# SMW keeps its setup state in the database from 7.0 on, so the tables are what
# tells an existing SMW store from one update.php is about to create.
wiki_smw_tables_exist() {
    local db_name db_prefix count
    [ "$WG_DB_TYPE" = "mysql" ] || return 2
    db_name=$(php /getMediawikiSettings.php --variable=wgDBname ${1:+--wiki="$1"}) || return 2
    [ -n "$db_name" ] || return 2
    db_prefix=$(php /getMediawikiSettings.php --variable=wgDBprefix ${1:+--wiki="$1"}) || return 2
    count=$(db_mysql -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '${db_name//\'/\'\'}' AND table_name = '${db_prefix//\'/\'\'}smw_object_ids'" 2>/dev/null) || return 2
    case "$count" in
        0) return 1 ;;
        1) return 0 ;;
        *) return 2 ;;
    esac
}

run_maintenance_script_if_needed () {
    local fingerprint_file="$MW_VOLUME/config/persistent/$1.info"
    if [ -f "$fingerprint_file" ]; then
        update_info="$(cat "$fingerprint_file" 2>/dev/null)"
    else
        update_info=""
    fi

    if [[ "$update_info" != "$2" && -n "$2" || "$2" == "always" ]]; then
        waitdatabase || {
            return $?
        }

        if [ -n "$update_wiki_id" ] && wiki_database_missing "$update_wiki_id"; then
            echo >&2 "$update_wiki_id: database not installed yet, skipping update"
            return 0
        fi

        # Only a wiki whose SMW tables are known to be absent can be newly set up.
        local smw_absent_before=
        if [ -n "$track_smw_setup" ]; then
            wiki_smw_tables_exist "$update_wiki_id"
            [ $? -eq 1 ] && smw_absent_before=1
        fi

        i=3
        while [ -n "${!i}" ]
        do
            if [ ! -f "$(echo "${!i}" | awk '{print $1}')" ]; then
                echo >&2 "Maintenance script does not exist: ${!i}"
                return 0;
            fi
            echo >&2 "Run maintenance script: ${!i}"
            runuser -c "php ${!i}" -s /bin/bash "$WWW_USER" || {
                rc=$?
                echo >&2 "An error occurred when the maintenance script ${!i} was running"
                return $rc
            }
            i=$((i+1))
        done

        if [ -n "$smw_absent_before" ] && wiki_smw_tables_exist "$update_wiki_id"; then
            SMW_NEWLY_SET_UP+=("$update_wiki_id")
        fi
        echo >&2 "Successful updated: $2"
        mkdir -p "$(dirname "$fingerprint_file")"
        echo "$2" > "$fingerprint_file"
    else
        echo >&2 "$1 is up to date: $2."
    fi
}

# The md5 of a getMediawikiSettings.php --versions --format=json result, which
# is what --format=md5 gives, so one call yields both the fingerprint and the
# extension list.
versions_md5() {
    printf '%s' "$1" | md5sum | cut -d' ' -f1
}

# Whether update.php should leave Semantic MediaWiki's table optimization to
# optimize_smw_stores: SMW is loaded (update.php only accepts --skip-optimize
# then), and it has optimizeStore.php (SMW 7.1 and later) to run it separately.
# $1 is the wiki's getMediawikiSettings.php --versions --format=json result.
smw_optimizes_separately() {
    [[ "$1" == *'"SemanticMediaWiki":'* ]] &&
        [ -f "$MW_HOME/extensions/SemanticMediaWiki/maintenance/optimizeStore.php" ]
}

# Run update.php for one wiki ($1, or empty for a single wiki) if its
# fingerprint changed. A wiki whose update skipped SMW's table optimization and
# succeeded is added to SMW_OPTIMIZE_WIKIS.
run_wiki_update() {
    local wiki_id="$1" fingerprint_name="$2" versions fingerprint update before after skip_optimize=
    versions=$(php /getMediawikiSettings.php --versions --format=json ${wiki_id:+--wiki="$wiki_id"})
    fingerprint="$MW_VERSION-$MW_CORE_VERSION-$MW_MAINTENANCE_UPDATE-$(versions_md5 "$versions")"
    update="maintenance/update.php --quick${wiki_id:+ --wiki=$wiki_id}"
    if smw_optimizes_separately "$versions"; then
        skip_optimize=1
        update="$update --skip-optimize"
    fi
    before=$(cat "$MW_VOLUME/config/persistent/$fingerprint_name.info" 2>/dev/null)
    run_maintenance_script_if_needed "$fingerprint_name" "$fingerprint" "$update" || return $?
    after=$(cat "$MW_VOLUME/config/persistent/$fingerprint_name.info" 2>/dev/null)
    if [ -n "$skip_optimize" ] && [ "$after" = "$fingerprint" ] && [ "$before" != "$after" ]; then
        SMW_OPTIMIZE_WIKIS+=("$wiki_id")
    fi
}

# Run SMW's table optimization (ANALYZE and OPTIMIZE TABLE) for each wiki given
# (an empty one is the single wiki). update.php skipped it so it would not keep
# the wiki offline; this runs while the wiki serves requests.
optimize_smw_stores() {
    local wiki_id
    for wiki_id in "$@"; do
        echo >&2 "Optimizing Semantic MediaWiki tables${wiki_id:+ for wiki: $wiki_id}"
        nice -n 20 runuser -c "php maintenance/run.php SemanticMediaWiki:optimizeStore${wiki_id:+ --wiki=$wiki_id}" -s /bin/bash "$WWW_USER" ||
            echo >&2 "An error occurred when optimizing Semantic MediaWiki tables${wiki_id:+ for wiki: $wiki_id}"
    done
}

run_autoupdate () {
    echo >&2 'Check for the need to run maintenance scripts'
    SMW_OPTIMIZE_WIKIS=()

    # Get all wiki IDs (if wiki farm) or use empty string for single wiki
    wiki_ids=$(get_wiki_ids)

    rc=0
    update_wiki_id=
    SMW_NEWLY_SET_UP=()
    track_smw_setup=
    if [ -f "$MW_HOME/extensions/SemanticMediaWiki/extension.json" ]; then
        track_smw_setup=1
    fi
    if [ -n "$wiki_ids" ]; then
        # Wiki farm: run update.php for each wiki
        echo >&2 "Wiki farm detected, running maintenance for all wikis..."
        while IFS= read -r wiki_id; do
            if [ -n "$wiki_id" ]; then
                echo >&2 "Running maintenance/update.php for wiki: $wiki_id"
                update_wiki_id=$wiki_id
                run_wiki_update "$wiki_id" "maintenance_update_$wiki_id" || {
                        rc=$?
                        echo >&2 "An error occurred when auto-update script was running for wiki: $wiki_id"
                    }
            fi
        done <<< "$wiki_ids"
        update_wiki_id=
    else
        # Single wiki (legacy mode)
        run_wiki_update "" maintenance_update || {
                rc=$?
                echo >&2 "An error occurred when auto-update script was running"
                return $rc
            }
    fi

    if [ "$rc" -ne 0 ]; then
        echo >&2 "Auto-update completed with errors"
        return $rc
    fi
    echo >&2 "Auto-update completed"
}

# Sessions are stored in the canasta_sessions table (CanastaDefaultSettings.php),
# so every wiki needs it whether or not update.php ran.
create_sessions_tables () {
    local wiki_ids wiki_id
    waitdatabase || return $?
    wiki_ids=$(get_wiki_ids)
    if [ -z "$wiki_ids" ]; then
        create_sessions_table ""
        return 0
    fi
    while IFS= read -r wiki_id; do
        [ -n "$wiki_id" ] && create_sessions_table "$wiki_id"
    done <<< "$wiki_ids"
    return 0
}

create_sessions_table () {
    if [ -n "$1" ] && wiki_database_missing "$1"; then
        return 0
    fi
    runuser -c "php maintenance/createSessionsTable.php${1:+ --wiki=$1}" -s /bin/bash "$WWW_USER" ||
        echo >&2 "Could not create the sessions table${1:+ for wiki: $1}"
}

run_maintenance_scripts() {
  # Iterate through all the .sh files in /maintenance-scripts/ directory
  for maintenance_script in $(find /maintenance-scripts/ -maxdepth 1 -mindepth 1 -type f -name "*.sh" | sort); do
    script_name=$(basename "$maintenance_script")

    # If the script's name starts with "mw_", run it with the run_mw_script function
    if [[ "$script_name" == mw* ]]; then
      run_mw_script "$script_name" &
    elif [[ "$script_name" == monitor-directories.sh ]]; then
      echo "Running $script_name with user $LINKS_USER..."
      nice -n 20 runuser -c "/maintenance-scripts/$script_name" -s /bin/bash "$LINKS_USER" &
    else
      # If the script's name doesn't start with "mw"
      echo "Running $script_name with user $WWW_USER..."
      nice -n 20 runuser -c "/maintenance-scripts/$script_name" -s /bin/bash "$WWW_USER" &
    fi
  done
}

# Naming convention:
# Scripts with names starting with "mw_" have corresponding enable variables.
# The enable variable is formed by converting the script's name to uppercase and replacing the first underscore with "_ENABLE_".
# For example, the enable variable for "mw_job_runner.sh" would be "MW_ENABLE_JOB_RUNNER".

run_mw_script() {
  sleep 3

  # Process the script name and create the corresponding enable variable
  local script_name="$1"
  script_name_no_ext="${script_name%.*}"
  script_name_upper=$(basename "$script_name_no_ext" | tr '[:lower:]' '[:upper:]')
  local MW_ENABLE_VAR="${script_name_upper/_/_ENABLE_}"

  if isTrue "${!MW_ENABLE_VAR}"; then
    echo "Running $script_name with user $WWW_USER..."
    nice -n 20 runuser -c "/maintenance-scripts/$script_name" -s /bin/bash "$WWW_USER"
  else
    echo >&2 "$script_name is disabled."
  fi
}

########## Run maintenance scripts ##########
#
# This block is the script's "executable" entry point. It only fires
# when the file is run directly (e.g. `/run-maintenance-scripts.sh &`
# from run-all.sh) — NOT when the file is sourced for its helper
# functions (which run-all.sh also does, with `. /run-maintenance-scripts.sh`).
# Without this guard, sourcing the file silently triggers a full
# maintenance run as a side effect, racing the explicit invocations
# elsewhere and producing misleading DB / schema errors in the logs.
# See issue #143.
if [ "${BASH_SOURCE[0]}" != "${0}" ]; then
    return 0
fi

# Check for valid configuration:
# - New architecture: config/wikis.yaml (wiki farm config used by FarmConfigLoader.php)
# - Legacy: config/LocalSettings.php or config/CommonSettings.php
echo "Checking for configuration..."
if [ -e "$MW_VOLUME/config/wikis.yaml" ] || [ -e "$MW_VOLUME/config/LocalSettings.php" ] || [ -e "$MW_VOLUME/config/CommonSettings.php" ]; then
  # run-all.sh has already run the auto-update before starting this script.
  if isTrue "$MW_AUTOUPDATE"; then
      waitdatabase
  fi
  run_maintenance_scripts
else
    set +x
    echo "Waiting for configuration (wikis.yaml or LocalSettings.php)..."
    n=6
    while [ ! -e "$MW_VOLUME/config/wikis.yaml" ] && [ ! -e "$MW_VOLUME/config/LocalSettings.php" ] && [ ! -e "$MW_VOLUME/config/CommonSettings.php" ]; do
        echo -n "#"
        if [ $n -eq 0 ]; then
            echo " Waiting for configuration..."
            n=6
        else
            ((n--))
        fi
        sleep 10
    done

    echo
    echo "Found configuration file"
    set -x
    # reload variables
    hide_secrets
    WG_DB_TYPE=$(get_mediawiki_db_var wgDBtype)
    WG_DB_SERVER=$(get_mediawiki_db_var wgDBserver)
    WG_DB_USER=$(get_mediawiki_db_var wgDBuser)
    WG_DB_PASSWORD=$(get_mediawiki_db_var wgDBpassword)
    show_secrets

    run_maintenance_scripts
fi

sleep 4
printf "\n\n>>>>> run-maintenance-scripts.sh <<<<<\n\n\n"
