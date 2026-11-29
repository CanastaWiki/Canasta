"""Tests for the CirrusSearch regex default in CanastaDefaultSettings.php.

Regex search stays on only when the Wikimedia extra plugin is configured
to serve it; otherwise CirrusSearch would fall back to Groovy, which
Elasticsearch no longer supports.
"""

import json
import os
import re
import shutil
import subprocess

import pytest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SETTINGS = os.path.join(
    REPO_ROOT, "_sources", "canasta", "CanastaDefaultSettings.php"
)

pytestmark = pytest.mark.skipif(shutil.which("php") is None, reason="needs php")


def regex_hook():
    with open(SETTINGS) as f:
        source = f.read()
    return re.search(
        r"^\$wgExtensionFunctions\[\] = static function \(\) \{\n"
        r"\tglobal \$wgCirrusSearchEnableRegex.*?^\};$",
        source, re.S | re.M,
    ).group(0)


def enable_regex(plugin_php):
    script = (
        "$wgExtensionFunctions = []; $wgCirrusSearchEnableRegex = true;"
        + plugin_php
        + regex_hook()
        + "foreach ( $wgExtensionFunctions as $f ) { $f(); }"
        "echo json_encode( $wgCirrusSearchEnableRegex );"
    )
    result = subprocess.run(
        ["php", "-r", script], capture_output=True, text=True, check=True
    )
    return json.loads(result.stdout)


@pytest.mark.parametrize("plugin_php", [
    "",
    "$wgCirrusSearchWikimediaExtraPlugin = [];",
    "$wgCirrusSearchWikimediaExtraPlugin = [ 'regex' => [ 'build' ] ];",
    "$wgCirrusSearchWikimediaExtraPlugin = [ 'super_detect_noop' => true ];",
])
def test_regex_off_without_plugin(plugin_php):
    assert enable_regex(plugin_php) is False


@pytest.mark.parametrize("plugin_php", [
    "$wgCirrusSearchWikimediaExtraPlugin = [ 'regex' => [ 'build', 'use' ] ];",
    "$wgCirrusSearchWikimediaExtraPlugin = "
    "[ 'regex' => [ 'build', 'use', 'max_inspect' => 10000 ] ];",
])
def test_regex_on_with_plugin(plugin_php):
    assert enable_regex(plugin_php) is True
