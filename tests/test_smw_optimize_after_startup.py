"""The startup update leaves Semantic MediaWiki's table optimization out of
update.php (--skip-optimize) for each wiki that loads SMW 7.1 or later, and
run-all.sh runs optimizeStore.php for those wikis in the background, so the
ANALYZE/OPTIMIZE TABLE pass no longer keeps the wiki offline."""

import hashlib
import os
import subprocess
import textwrap


REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RMS = os.path.join(REPO_ROOT, "_sources", "scripts", "run-maintenance-scripts.sh")
RUN_ALL = os.path.join(REPO_ROOT, "_sources", "scripts", "run-all.sh")

WITH_SMW = '{"MediaWiki":"1.47.1","SemanticMediaWiki":"7.4.1 (bcc3cbf)"}'
WITHOUT_SMW = '{"MediaWiki":"1.47.1","Cite":"1.0.0"}'


def _run(tmp_path, wiki_ids, smw_wikis="", optimize_store=True, failing="",
         body="run_autoupdate"):
    """Run body with the real update logic. Wikis named in smw_wikis load SMW
    (the single wiki is "single"); update.php fails for wikis in failing."""
    mw_volume = tmp_path / "mediawiki"
    (mw_volume / "config").mkdir(parents=True, exist_ok=True)
    smw = tmp_path / "w" / "extensions" / "SemanticMediaWiki" / "maintenance"
    smw.mkdir(parents=True, exist_ok=True)
    if optimize_store:
        (smw / "optimizeStore.php").write_text("<?php\n")
    script = textwrap.dedent("""
        export MW_VOLUME=%(mw_volume)s MW_HOME=%(mw_home)s
        export MW_VERSION=1.47 MW_CORE_VERSION=1.47.1 MW_MAINTENANCE_UPDATE=1
        php() {
            local wiki= arg
            for arg in "$@"; do
                case "$arg" in --wiki=*) wiki="${arg#--wiki=}" ;; esac
            done
            case "$*" in
                *--versions*--format=json*)
                    case " %(smw_wikis)s " in
                        *" ${wiki:-single} "*) printf '%%s' '%(with_smw)s' ;;
                        *) printf '%%s' '%(without_smw)s' ;;
                    esac ;;
            esac
        }
        get_mediawiki_db_var() { echo ""; }
        . %(rms)s
        WG_DB_TYPE=sqlite
        WWW_USER=www-data
        get_wiki_ids() { printf '%%s' "%(wiki_ids)s"; }
        waitdatabase() { return 0; }
        nice() { shift 2; "$@"; }
        runuser() {
            echo "RAN $2"
            local wiki="${2##*--wiki=}"
            wiki="${wiki%%%% *}"
            [ "$wiki" = "$2" ] && wiki=single
            case " %(failing)s " in *" $wiki "*) return 1 ;; esac
            return 0
        }
        mkdir -p maintenance && touch maintenance/update.php
        %(body)s
        echo "RECORDED ${#SMW_OPTIMIZE_WIKIS[@]}: ${SMW_OPTIMIZE_WIKIS[*]}"
    """) % {
        "mw_volume": mw_volume,
        "mw_home": tmp_path / "w",
        "rms": RMS,
        "smw_wikis": smw_wikis,
        "with_smw": WITH_SMW,
        "without_smw": WITHOUT_SMW,
        "wiki_ids": wiki_ids,
        "failing": failing,
        "body": body,
    }
    result = subprocess.run(
        ["bash", "-c", script], capture_output=True, text=True, cwd=tmp_path,
    )
    ran = [l for l in result.stdout.splitlines() if l.startswith("RAN ")]
    recorded = [l for l in result.stdout.splitlines() if l.startswith("RECORDED ")]
    return result, ran, recorded[-1]


def test_smw_wiki_skips_optimization_and_is_recorded(tmp_path):
    result, ran, recorded = _run(tmp_path, "alpha\nbeta\n", smw_wikis="alpha")
    assert result.returncode == 0, result.stderr
    assert ran == [
        "RAN php maintenance/update.php --quick --wiki=alpha --skip-optimize",
        "RAN php maintenance/update.php --quick --wiki=beta",
    ]
    assert recorded == "RECORDED 1: alpha"


def test_single_wiki_with_smw(tmp_path):
    _, ran, recorded = _run(tmp_path, "", smw_wikis="single")
    assert ran == ["RAN php maintenance/update.php --quick --skip-optimize"]
    assert recorded == "RECORDED 1: "


def test_smw_without_optimize_store_keeps_the_optimization(tmp_path):
    _, ran, recorded = _run(tmp_path, "alpha\n", smw_wikis="alpha", optimize_store=False)
    assert ran == ["RAN php maintenance/update.php --quick --wiki=alpha"]
    assert recorded == "RECORDED 0: "


def test_failed_update_is_not_recorded(tmp_path):
    _, _, recorded = _run(tmp_path, "alpha\n", smw_wikis="alpha", failing="alpha")
    assert recorded == "RECORDED 0: "


def test_skipped_update_is_not_recorded(tmp_path):
    _run(tmp_path, "alpha\n", smw_wikis="alpha")
    _, ran, recorded = _run(tmp_path, "alpha\n", smw_wikis="alpha")
    assert ran == [] and recorded == "RECORDED 0: "


def test_fingerprint_is_the_md5_of_the_versions(tmp_path):
    _run(tmp_path, "alpha\n", smw_wikis="alpha")
    info = tmp_path / "mediawiki" / "config" / "persistent" / "maintenance_update_alpha.info"
    assert info.read_text().strip() == "1.47-1.47.1-1-" + hashlib.md5(WITH_SMW.encode()).hexdigest()


def test_optimize_runs_optimize_store_for_each_wiki(tmp_path):
    result, ran, _ = _run(
        tmp_path, "", failing="alpha",
        body='optimize_smw_stores alpha beta ""',
    )
    assert result.returncode == 0, result.stderr
    assert ran == [
        "RAN php maintenance/run.php SemanticMediaWiki:optimizeStore --wiki=alpha",
        "RAN php maintenance/run.php SemanticMediaWiki:optimizeStore --wiki=beta",
        "RAN php maintenance/run.php SemanticMediaWiki:optimizeStore",
    ]
    assert "An error occurred when optimizing Semantic MediaWiki tables for wiki: alpha" in result.stderr


def test_run_all_optimizes_in_the_background_before_services_start():
    with open(RUN_ALL) as f:
        content = f.read()
    call = content.find('optimize_smw_stores "${SMW_OPTIMIZE_WIKIS[@]}" &')
    assert call != -1
    assert call > content.find("run_autoupdate\n")
    assert call < content.find('echo "Starting services..."')
