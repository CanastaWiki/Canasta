"""supervise_wiki_loops in functions.sh keeps one background loop per wiki in
wikis.yaml while the container runs: a wiki added to the list gets a loop, a
removed wiki's loop is stopped, and the other wikis' loops keep running. An
empty list, which is also what a file caught mid-write reads as, stops
nothing."""

import os
import signal
import subprocess
import textwrap
import time

import pytest


REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
FUNCTIONS = os.path.join(REPO_ROOT, "_sources", "scripts", "functions.sh")


def _alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class Supervisor:
    def __init__(self, tmp_path):
        self.wikis = tmp_path / "wikis"
        self.starts = tmp_path / "starts"
        self.starts.touch()
        script = textwrap.dedent("""
            . %s
            get_wiki_ids() { cat "$WIKIS"; }
            # Record the wiki and this loop's PID, then stay running.
            loop() {
                echo "$1 $(exec sh -c 'echo $PPID')" >> "$STARTS"
                exec sleep 1000
            }
            supervise_wiki_loops loop
        """) % FUNCTIONS
        env = os.environ.copy()
        env.update({
            "WIKIS": str(self.wikis),
            "STARTS": str(self.starts),
            "WIKI_LIST_POLL_SECONDS": "0.1",
        })
        self.set_wikis("main", "docs")
        self.proc = subprocess.Popen(
            ["bash", "-c", script], env=env, start_new_session=True)

    def set_wikis(self, *ids):
        self.wikis.write_text("".join(i + "\n" for i in ids))

    def started(self):
        return [(w, int(p)) for w, p in
                (line.split() for line in self.starts.read_text().splitlines())]

    def running(self):
        """The wikis whose most recent loop is alive, with its PID."""
        latest = dict(self.started())
        return {w: p for w, p in latest.items() if _alive(p)}

    def wait_for(self, predicate, timeout=5):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate():
                return
            time.sleep(0.05)
        raise AssertionError("timed out; started=%s" % self.started())

    def stop(self):
        os.killpg(self.proc.pid, signal.SIGKILL)
        self.proc.wait()


@pytest.fixture
def supervisor(tmp_path):
    sup = Supervisor(tmp_path)
    yield sup
    sup.stop()


def test_starts_a_loop_per_wiki(supervisor):
    supervisor.wait_for(lambda: set(supervisor.running()) == {"main", "docs"})
    time.sleep(0.3)
    assert len(supervisor.started()) == 2


def test_added_wiki_gets_a_loop_and_others_keep_theirs(supervisor):
    supervisor.wait_for(lambda: set(supervisor.running()) == {"main", "docs"})
    before = supervisor.running()
    supervisor.set_wikis("main", "docs", "new")
    supervisor.wait_for(lambda: "new" in supervisor.running())
    after = supervisor.running()
    assert after["main"] == before["main"]
    assert after["docs"] == before["docs"]


def test_removed_wikis_loop_stops_and_others_keep_theirs(supervisor):
    supervisor.wait_for(lambda: set(supervisor.running()) == {"main", "docs"})
    before = supervisor.running()
    supervisor.set_wikis("main")
    supervisor.wait_for(lambda: not _alive(before["docs"]))
    assert supervisor.running() == {"main": before["main"]}


def test_empty_list_stops_nothing(supervisor):
    supervisor.wait_for(lambda: set(supervisor.running()) == {"main", "docs"})
    before = supervisor.running()
    supervisor.set_wikis()
    time.sleep(0.5)
    assert supervisor.running() == before


def test_readded_wiki_gets_a_new_loop(supervisor):
    supervisor.wait_for(lambda: set(supervisor.running()) == {"main", "docs"})
    old = supervisor.running()["docs"]
    supervisor.set_wikis("main")
    supervisor.wait_for(lambda: not _alive(old))
    supervisor.set_wikis("main", "docs")
    supervisor.wait_for(lambda: "docs" in supervisor.running())
    assert supervisor.running()["docs"] != old
