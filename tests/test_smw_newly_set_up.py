"""run_autoupdate records in SMW_NEWLY_SET_UP each wiki whose update.php run
created Semantic MediaWiki's tables, so run-all.sh tells the user to run
rebuildData only for those wikis.

From SMW 7.0 the setup state lives in each wiki's database rather than in
.smw.json, so the check looks for the smw_object_ids table before and after
update.php."""

import os
import subprocess
import textwrap


REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RMS = os.path.join(REPO_ROOT, "_sources", "scripts", "run-maintenance-scripts.sh")
RUN_ALL = os.path.join(REPO_ROOT, "_sources", "scripts", "run-all.sh")


def _run(tmp_path, wiki_ids, had_smw="", gets_smw="", smw_installed=True,
         lookup_fails="", db_type="mysql", prefix=""):
    """Run run_autoupdate with the real per-wiki update logic and return the
    wikis it recorded, plus every SMW table lookup it made.

    Each wiki's database is db_<wiki>. had_smw names the wikis whose SMW
    tables exist before the update, gets_smw the wikis whose update.php
    creates them, and lookup_fails the wikis whose table lookup fails."""
    mw_volume = tmp_path / "mediawiki"
    (mw_volume / "config").mkdir(parents=True, exist_ok=True)
    mw_home = tmp_path / "w"
    if smw_installed:
        (mw_home / "extensions" / "SemanticMediaWiki").mkdir(parents=True, exist_ok=True)
        (mw_home / "extensions" / "SemanticMediaWiki" / "extension.json").write_text("{}")
    tables = tmp_path / "tables"
    tables.mkdir(exist_ok=True)
    for wiki in had_smw.split():
        (tables / f"db_{wiki}").touch()
    script = textwrap.dedent("""
        export MW_VOLUME=%(mw_volume)s MW_HOME=%(mw_home)s
        export MW_VERSION=1.47 MW_CORE_VERSION=1.47.1 MW_MAINTENANCE_UPDATE=1
        php() {
            local wiki= arg
            for arg in "$@"; do
                case "$arg" in --wiki=*) wiki="${arg#--wiki=}" ;; esac
            done
            case "$*" in
                *--variable=wgDBname*) echo "db_${wiki:-single}" ;;
                *--variable=wgDBprefix*) echo "%(prefix)s" ;;
                *--versions*) echo hash ;;
            esac
        }
        get_mediawiki_db_var() { echo ""; }
        . %(rms)s
        WG_DB_TYPE=%(db_type)s
        WG_DB_SERVER=db
        WG_DB_USER=root
        WG_DB_PASSWORD=secret
        get_wiki_ids() { printf '%%s' "%(wiki_ids)s"; }
        waitdatabase() { return 0; }
        mysql() {
            case "$*" in
                *information_schema*)
                    echo "LOOKUP $*" >> %(log)s
                    db=$(echo "$*" | sed -n "s/.*table_schema = '\\([^']*\\)'.*/\\1/p")
                    case " %(lookup_fails)s " in *" ${db#db_} "*) return 1 ;; esac
                    if [ -e %(tables)s/"$db" ]; then echo 1; else echo 0; fi ;;
            esac
        }
        runuser() {
            local wiki="${2##*--wiki=}"
            [ "$wiki" = "$2" ] && wiki=single
            case " %(gets_smw)s " in *" $wiki "*) touch %(tables)s/"db_$wiki" ;; esac
            echo "RAN $2"
        }
        mkdir -p maintenance && touch maintenance/update.php
        run_autoupdate
        echo "RECORDED ${#SMW_NEWLY_SET_UP[@]}: ${SMW_NEWLY_SET_UP[*]}"
    """) % {
        "mw_volume": mw_volume,
        "mw_home": mw_home,
        "rms": RMS,
        "db_type": db_type,
        "prefix": prefix,
        "wiki_ids": wiki_ids,
        "lookup_fails": lookup_fails,
        "tables": tables,
        "gets_smw": gets_smw,
        "log": tmp_path / "lookups.log",
    }
    result = subprocess.run(
        ["bash", "-c", script], capture_output=True, text=True, cwd=tmp_path,
    )
    assert result.returncode == 0, result.stderr
    recorded = [l for l in result.stdout.splitlines() if l.startswith("RECORDED ")]
    log = tmp_path / "lookups.log"
    lookups = log.read_text().splitlines() if log.exists() else []
    return recorded[-1], lookups


def test_wiki_whose_update_creates_smw_tables_is_recorded(tmp_path):
    recorded, _ = _run(tmp_path, "alpha\nbeta\n", had_smw="alpha", gets_smw="alpha beta")
    assert recorded == "RECORDED 1: beta"


def test_wiki_that_already_had_smw_is_not_recorded(tmp_path):
    recorded, _ = _run(tmp_path, "alpha\n", had_smw="alpha", gets_smw="alpha")
    assert recorded == "RECORDED 0: "


def test_wiki_without_smw_enabled_is_not_recorded(tmp_path):
    recorded, _ = _run(tmp_path, "alpha\n")
    assert recorded == "RECORDED 0: "


def test_failed_lookup_is_not_taken_as_new(tmp_path):
    recorded, _ = _run(tmp_path, "alpha\n", gets_smw="alpha", lookup_fails="alpha")
    assert recorded == "RECORDED 0: "


def test_single_wiki_is_recorded_without_an_id(tmp_path):
    recorded, _ = _run(tmp_path, "", gets_smw="single")
    assert recorded == "RECORDED 1: "


def test_lookup_uses_the_wiki_database_and_table_prefix(tmp_path):
    _, lookups = _run(tmp_path, "alpha\n", prefix="mw_")
    assert lookups[0].endswith(
        "-N -B -e SELECT COUNT(*) FROM information_schema.tables"
        " WHERE table_schema = 'db_alpha' AND table_name = 'mw_smw_object_ids'"
    )


def test_no_lookup_without_smw_installed(tmp_path):
    recorded, lookups = _run(tmp_path, "alpha\n", smw_installed=False)
    assert recorded == "RECORDED 0: " and lookups == []


def test_no_lookup_on_sqlite(tmp_path):
    recorded, lookups = _run(tmp_path, "alpha\n", db_type="sqlite")
    assert recorded == "RECORDED 0: " and lookups == []


def test_skipped_update_makes_no_lookup(tmp_path):
    _run(tmp_path, "alpha\n", gets_smw="alpha")
    (tmp_path / "lookups.log").unlink()
    recorded, lookups = _run(tmp_path, "alpha\n", had_smw="alpha")
    assert recorded == "RECORDED 0: " and lookups == []


def test_run_all_no_longer_reads_smw_json():
    with open(RUN_ALL) as f:
        content = f.read()
    assert "/.smw.json" not in content
    assert 'SMW_NEWLY_SET_UP[@]' in content
