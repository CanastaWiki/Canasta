# read variables from LocalSettings.php
get_mediawiki_variable() {
    php /getMediawikiSettings.php --variable="$1" --format="${2:-string}"
}

get_mediawiki_db_var() {
    case $1 in
        "wgDBtype")     field="type" ;;
        "wgDBserver")   field="host" ;;
        "wgDBname")     field="dbname" ;;
        "wgDBuser")     field="user" ;;
        "wgDBpassword") field="password" ;;
        *)
            echo "Unexpected variable name passed to the get_mediawiki_db_var() function: $1"
            return
    esac
    # When wgDBservers is configured (load balancing), the scalar wgDB* globals
    # may be unset, so pull the field from the first server entry. Otherwise fall
    # back to the scalar variable.
    servers=$(php /getMediawikiSettings.php --variable=wgDBservers --format=json)
    value=$(php -r '$s = json_decode($argv[1], true); echo (is_array($s) && isset($s[0][$argv[2]])) ? $s[0][$argv[2]] : "";' "$servers" "$field")
    if [ -z "$value" ]; then
        value=$(get_mediawiki_variable "$1")
    fi
    echo "$value"
}

isTrue() {
    case $1 in
        "True" | "TRUE" | "true" | 1)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

isFalse() {
    case $1 in
        "True" | "TRUE" | "true" | 1)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

make_dir_writable() {
    find "$@" '(' -type f -o -type d ')' \
       -not '(' '(' -user "$WWW_USER" -perm -u=w ')' -o \
           '(' -group "$WWW_GROUP" -perm -g=w ')' -o \
           '(' -perm -o=w ')' \
         ')' \
         -exec chgrp "$WWW_GROUP" {} + -exec chmod g=rwX {} +
}

# Make $MW_VOLUME/config, except persistent/, unwritable by the web server
# user: anything it owns goes to the owner of wikis.yaml (the user the CLI
# writes as, or root), and group and other write is removed.
protect_config() {
    local config="$MW_VOLUME/config" owner www_uid
    [ -d "$config" ] || return 0
    www_uid=$(id -u "$WWW_USER")
    owner=$(stat -c '%u' "$config/wikis.yaml" 2>/dev/null) || owner=0
    [ "$owner" = "$www_uid" ] && owner=0
    find "$config" -path "$config/persistent" -prune -o \
        -user "$WWW_USER" -exec chown -h "$owner" {} + 2>/dev/null
    find "$config" -path "$config/persistent" -prune -o \
        ! -type l -perm /go=w -exec chmod go-w {} + 2>/dev/null
    return 0
}

get_wiki_ids() {
    # Get all wiki IDs from wikis.yaml
    # Returns one wiki ID per line, or empty if wikis.yaml doesn't exist
    local wikis_yaml="$MW_VOLUME/config/wikis.yaml"
    if [ -f "$wikis_yaml" ]; then
        php -r "
            \$config = yaml_parse_file('$wikis_yaml');
            if (\$config && isset(\$config['wikis'])) {
                foreach (\$config['wikis'] as \$wiki) {
                    if (isset(\$wiki['id'])) {
                        echo \$wiki['id'] . \"\\n\";
                    }
                }
            }
        "
    fi
}

# Keep one background loop per wiki in wikis.yaml, following the file as it
# changes while the container runs: a wiki added to it gets a loop, and a
# removed wiki's loop is stopped (a batch it already started runs to the end).
# Runs until the container stops.
#
# $1 is the function run in the background for each wiki, given its ID.
# An empty list is ignored rather than stopping every loop: it is also what
# reading a file caught mid-write returns.
supervise_wiki_loops() {
    local loop_fn="$1" running="" next wiki_id entry
    while true; do
        next=""
        while IFS= read -r wiki_id; do
            wiki_id="${wiki_id//[[:space:]]/}"
            [ -n "$wiki_id" ] && next="$next $wiki_id"
        done <<< "$(get_wiki_ids)"

        if [ -n "$next" ]; then
            # Stop the loops of wikis no longer listed, and keep the rest.
            local kept=""
            for entry in $running; do
                if [[ " $next " == *" ${entry%=*} "* ]] && kill -0 "${entry#*=}" 2>/dev/null; then
                    kept="$kept $entry"
                else
                    kill "${entry#*=}" 2>/dev/null
                fi
            done
            running="$kept"

            for wiki_id in $next; do
                if [[ " $running " != *" $wiki_id="* ]]; then
                    "$loop_fn" "$wiki_id" &
                    running="$running $wiki_id=$!"
                fi
            done
        fi

        sleep "${WIKI_LIST_POLL_SECONDS:-10}"
    done
}

get_wiki_urls() {
    # Get all wiki URLs (host[:port][/path]) from wikis.yaml
    # Returns one URL per line, or empty if wikis.yaml doesn't exist
    local wikis_yaml="$MW_VOLUME/config/wikis.yaml"
    if [ -f "$wikis_yaml" ]; then
        php -r "
            \$config = yaml_parse_file('$wikis_yaml');
            if (\$config && isset(\$config['wikis'])) {
                foreach (\$config['wikis'] as \$wiki) {
                    if (isset(\$wiki['url'])) {
                        echo \$wiki['url'] . \"\\n\";
                    }
                }
            }
        "
    fi
}
