import json
import subprocess
import threading
from datetime import date, datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from zoneinfo import ZoneInfo

import pytest

import vibepulse
from vibepulse import Clock, Config, DayUsage, Discovery, ReportError

TIMEZONE = "America/Chicago"


def clock(text, timezone=TIMEZONE):
    return Clock(
        datetime.fromisoformat(text).replace(tzinfo=ZoneInfo(timezone)).timestamp(), timezone
    )


def day(cost, model="opus", machine="m1"):
    return DayUsage(cost, {model: cost}, {machine: cost})


class FakeAgentsview:
    """Answers like agentsview: only usage since the requested day, and only the agents and
    machine names that have some."""

    def __init__(self, usage, broken=()):
        self.usage = usage
        self.broken = set(broken)
        self.asked = []

    def __call__(self, config, timezone):
        return self

    def discover(self, since):
        self.asked.append(since)
        if "discovery" in self.broken:
            raise ReportError("offline")
        found = {agent: self._since(agent, since) for agent in self.usage}
        machines = {m for days in found.values() for usage in days.values() for m in usage.machines}
        labels = {"m1": "laptop", "m2": "old laptop"}
        return Discovery(
            sorted(agent for agent, days in found.items() if days),
            {machine: labels[machine] for machine in machines},
        )

    def days(self, agent, since):
        if agent in self.broken:
            raise ReportError("broken archive")
        return self._since(agent, since)

    def _since(self, agent, since):
        return {key: usage for key, usage in self.usage[agent].items() if key >= since.isoformat()}


def report(source, at, folder, config=None, **options):
    moment = at if isinstance(at, Clock) else clock(at)
    return vibepulse.usage_report(config or Config(), moment, folder, make_source=source, **options)


def series(chart):
    return {item["name"]: item["values"] for item in chart["series"]}


def totals(chart):
    return {item["name"]: item["total"] for item in chart["series"]}


def test_each_view_adds_up_its_own_window(tmp_path):
    source = FakeAgentsview(
        {
            "claude": {"2026-01-01": day(100), "2026-12-19": day(4), "2026-12-25": day(1)},
            "codex": {"2026-11-26": day(10, "gpt"), "2026-12-18": day(2, "gpt")},
        }
    )

    views = report(source, "2026-12-25T09:00", tmp_path, year=True)["views"]

    agent = views["agent"]
    assert totals(agent["today"]) == {"Claude Code": 1}
    assert series(agent["week"]) == {"Claude Code": [4, 4, 4, 4, 4, 4, 5]}
    assert totals(agent["month"]) == {"Claude Code": 5, "Codex": 12}
    assert totals(agent["year"]) == {"Claude Code": 105, "Codex": 12}
    assert series(agent["year"])["Claude Code"] == [100, *[0] * 10, 5]
    assert totals(views["model"]["month"]) == {"gpt": 12, "opus": 5}
    assert totals(views["machine"]["month"]) == {"laptop": 17}
    assert source.asked == [date(2026, 1, 1)]


def test_today_climbs_through_the_samples_taken_today(tmp_path):
    source = FakeAgentsview({"claude": {"2026-12-24": day(9)}, "codex": {}})
    report(source, "2026-12-24T23:00", tmp_path)
    source.usage["claude"]["2026-12-25"] = day(1)
    report(source, "2026-12-25T08:00", tmp_path)
    source.usage["claude"]["2026-12-25"] = day(3)
    source.usage["codex"]["2026-12-25"] = day(2, "gpt")

    today = report(source, "2026-12-25T09:00", tmp_path)["views"]["agent"]["today"]

    assert today["times"] == [clock("2026-12-25T08:00").now, clock("2026-12-25T09:00").now]
    assert series(today) == {"Claude Code": [1, 3], "Codex": [0, 2]}


@pytest.mark.parametrize("left", [{}, {"2026-12-24": day(9)}], ids=["removed", "none-today"])
def test_spend_that_agentsview_drops_today_leaves_a_shared_machine(tmp_path, left):
    source = FakeAgentsview({"claude": {"2026-12-25": day(5)}, "codex": {"2026-12-25": day(2)}})
    report(source, "2026-12-25T08:00", tmp_path)
    source.usage["claude"] = left

    dropped = report(source, "2026-12-25T09:00", tmp_path)["views"]
    source.usage["claude"] = {"2026-12-25": day(1)}
    regained = report(source, "2026-12-25T10:00", tmp_path)["views"]

    assert series(dropped["machine"]["today"]) == {"laptop": [2, 2]}
    assert series(regained["agent"]["today"]) == {"Claude Code": [0, 0, 1], "Codex": [2, 2, 2]}


def test_a_failing_agent_keeps_its_numbers_and_the_others_update(tmp_path):
    source = FakeAgentsview({"claude": {"2026-12-25": day(1)}, "codex": {"2026-12-25": day(2)}})
    report(source, "2026-12-25T08:00", tmp_path)
    source.usage = {"claude": {"2026-12-25": day(5)}, "codex": {"2026-12-25": day(7)}}
    source.broken = {"claude"}

    result = report(source, "2026-12-25T09:00", tmp_path)

    assert result["errors"] == ["Claude Code: broken archive"]
    assert result["updatedAt"] == clock("2026-12-25T08:00").now
    assert series(result["views"]["agent"]["today"]) == {"Claude Code": [1, 1], "Codex": [2, 7]}


def test_a_failed_discovery_shows_what_is_stored(tmp_path):
    source = FakeAgentsview({"claude": {"2026-12-25": day(1)}})
    report(source, "2026-12-25T08:00", tmp_path)
    source.broken = {"discovery"}

    result = report(source, "2026-12-25T09:00", tmp_path)

    assert result["errors"] == ["offline"]
    assert result["todayTotal"] == 1


def test_usage_that_agentsview_no_longer_has_goes_away_only_inside_the_window(tmp_path):
    source = FakeAgentsview({"claude": {"2026-03-05": day(8), "2026-12-25": day(1)}})
    report(source, "2026-12-25T08:00", tmp_path, year=True)
    source.usage = {"claude": {}}

    year = report(source, "2026-12-25T09:00", tmp_path)["views"]["agent"]["year"]

    assert totals(year) == {"Claude Code": 8}


def test_an_older_machine_keeps_its_name_after_a_30_day_refresh(tmp_path):
    source = FakeAgentsview(
        {"claude": {"2026-03-05": day(8, machine="m2"), "2026-12-25": day(1, machine="m1")}}
    )
    report(source, "2026-12-25T08:00", tmp_path, year=True)

    year = report(source, "2026-12-25T09:00", tmp_path)["views"]["machine"]["year"]

    assert totals(year) == {"laptop": 1, "old laptop": 8}


def test_the_year_is_ready_only_after_a_complete_import_today(tmp_path):
    source = FakeAgentsview({"claude": {"2026-12-25": day(1)}}, broken={"claude"})
    assert not report(source, "2026-12-25T08:00", tmp_path, year=True)["yearReady"]
    source.broken = set()
    assert not report(source, "2026-12-25T08:05", tmp_path)["yearReady"]
    assert report(source, "2026-12-25T08:10", tmp_path, year=True)["yearReady"]
    assert report(source, "2026-12-25T08:15", tmp_path)["yearReady"]
    assert not report(source, "2026-12-26T08:00", tmp_path)["yearReady"]


@pytest.mark.parametrize(
    ("config", "at"),
    [
        (Config(server="https://other.example"), "2026-12-25T09:00"),
        (Config(), clock("2026-12-25T09:00", "Asia/Tokyo")),
    ],
    ids=["server", "timezone"],
)
def test_stored_usage_is_not_shown_for_another_source_or_timezone(tmp_path, config, at):
    source = FakeAgentsview({"claude": {"2026-12-25": day(1)}})
    report(source, "2026-12-25T08:00", tmp_path)

    assert report(source, at, tmp_path, config, cached=True)["todayTotal"] == 0


def test_hidden_agents_are_kept_but_not_counted(tmp_path):
    source = FakeAgentsview({"claude": {"2026-12-25": day(1)}, "codex": {"2026-12-25": day(2)}})
    hiding = Config(hidden_agents=frozenset({"codex"}))

    result = report(source, "2026-12-25T08:00", tmp_path, hiding)

    assert result["todayTotal"] == 1
    assert totals(result["views"]["machine"]["today"]) == {"laptop": 1}
    assert [(agent["id"], agent["hidden"]) for agent in result["agents"]] == [
        ("claude", False),
        ("codex", True),
    ]
    assert report(source, "2026-12-25T08:01", tmp_path, cached=True)["todayTotal"] == 3


def test_a_series_has_one_color_in_every_view(tmp_path):
    source = FakeAgentsview(
        {
            "aider": {"2026-02-01": day(5)},
            "claude": {"2026-12-20": day(1)},
            "codex": {"2026-12-25": day(1)},
        }
    )
    views = report(source, "2026-12-25T08:00", tmp_path, year=True)["views"]["agent"]

    colors = [{item["name"]: item["color"] for item in view["series"]} for view in views.values()]
    assert colors == [
        {"Codex": "#FF7F0E"},
        {"Claude Code": "#1F77B4", "Codex": "#FF7F0E"},
        {"Claude Code": "#1F77B4", "Codex": "#FF7F0E"},
        {"Claude Code": "#1F77B4", "Codex": "#FF7F0E", "Aider": "#2CA02C"},
    ]


def test_days_start_at_local_midnight_across_a_clock_change():
    # Clocks in Chicago went forward on 2026-03-08.
    after = clock("2026-03-09T12:00")
    assert after.start_of(date(2026, 3, 9)) - after.start_of(date(2026, 3, 8)) == 23 * 3600


@pytest.mark.parametrize(
    ("today", "start"),
    [("2026-12-31T12:00", date(2026, 1, 1)), ("2028-02-29T12:00", date(2027, 3, 1))],
)
def test_the_year_is_twelve_calendar_months(today, start):
    assert clock(today).year_start == start


@pytest.mark.parametrize(
    ("setting", "timezone"),
    [(":Asia/Tokyo", "Asia/Tokyo"), ("UTC0", "UTC"), ("/etc/localtime", "UTC")],
)
def test_a_timezone_setting_that_is_not_a_known_name_means_utc(monkeypatch, setting, timezone):
    monkeypatch.setenv("TZ", setting)
    assert vibepulse.system_timezone() == timezone


def test_reports_accept_both_ways_agentsview_writes_money():
    row = {
        "date": "2026-12-25",
        "totalCost": {"microdollars": 1_500_000},
        "modelBreakdowns": [{"modelName": "opus", "cost": 1.5}],
        "machineBreakdowns": [{"machineName": "", "cost": "1.5"}],
    }
    assert vibepulse.parse_days(json.dumps({"daily": [row]}).encode()) == {
        "2026-12-25": DayUsage(1.5, {"opus": 1.5}, {"": 1.5})
    }


@pytest.mark.parametrize(
    "row",
    [
        {"date": "someday", "totalCost": 1},
        {"date": "2026-12-25", "totalCost": "NaN"},
        {"date": "2026-12-25", "totalCost": 1, "modelBreakdowns": [{"modelName": "opus"}]},
    ],
)
def test_a_malformed_row_fails_the_report_instead_of_lowering_the_total(row):
    good = {"date": "2026-12-24", "totalCost": 1}
    with pytest.raises(ReportError):
        vibepulse.parse_days(json.dumps({"daily": [good, row]}).encode())


def test_agentsview_failures_show_their_explanation(tmp_path):
    tool = tmp_path / "agentsview"
    tool.write_text(
        '#!/bin/sh\necho "syncing 1/2" >&2\n'
        """echo '{"error":"validation","message":"archive is locked"}'\necho "Usage: agentsview" >&2\nexit 65\n"""
    )
    tool.chmod(0o755)

    result = vibepulse.usage_report(
        Config(agentsview_path=str(tool)), clock("2026-12-25T08:00"), tmp_path / "state"
    )

    assert result["errors"] == ["archive is locked"]


def test_the_reason_a_mise_shim_failed_is_shown_instead_of_its_footer():
    # What mise 2026.12.15 prints.
    errors = b"""\
mise ERROR agentsview is not a valid shim.
mise ERROR Version: 2026.12.15 linux-x64 (2026-12-21)
mise ERROR Run with --verbose or MISE_VERBOSE=1 for more information
"""
    result = subprocess.CompletedProcess([], 1, b"", errors)
    assert vibepulse.failure_reason(result) == "mise ERROR agentsview is not a valid shim."


@pytest.mark.parametrize(
    "settings",
    ["[]", '{"hiddenAgents": "codex"}', '{"includeAutomated": false}', '{"server": 5}'],
)
def test_wrong_settings_are_refused(settings):
    with pytest.raises(ReportError):
        Config.parse(settings)


@pytest.fixture
def server():
    """An AgentsView server that records what it was asked."""

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append((self.path, self.headers.get("Authorization")))
            if self.path.startswith("/moved"):
                self.send_response(302)
                self.send_header("Location", f"http://localhost:{self.server.server_port}/other")
                self.end_headers()
                return
            self.send_response(500 if self.path.startswith("/cut/500") else 200)
            if self.path.startswith("/cut"):
                self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b'{"daily":[],"machine_labels":{"m1":"studio"}}')

        def log_message(self, *_):
            pass

    requests = []
    http = HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=http.serve_forever)
    thread.start()
    yield f"http://127.0.0.1:{http.server_port}", requests
    http.shutdown()
    thread.join()
    http.server_close()


@pytest.fixture
def token_file(tmp_path):
    path = tmp_path / "token"
    path.write_text("secret\n")
    return str(path)


def test_the_server_is_asked_for_the_configured_sessions(server, token_file):
    url, requests = server
    config = Config(server=url, server_token_file=token_file, include_automated=False)

    found = vibepulse.ServerSource(config, TIMEZONE).discover(date(2026, 11, 26))

    assert found.machine_labels == {"m1": "studio"}
    path, authorization = requests[0]
    assert path == (
        "/api/v1/usage/summary?from=2026-11-26&no_default_range=true"
        "&timezone=America%2FChicago&breakdowns=true&include_automated=false"
    )
    assert authorization == "Bearer secret"


def test_a_redirect_does_not_carry_the_token(server, token_file):
    url, requests = server
    source = vibepulse.ServerSource(
        Config(server=url + "/moved", server_token_file=token_file), TIMEZONE
    )
    source.days("claude", date(2026, 12, 1))

    assert [authorization for _, authorization in requests] == ["Bearer secret", None]


@pytest.mark.parametrize(("path", "message"), [("/cut", "server failed"), ("/cut/500", "HTTP 500")])
def test_an_answer_that_is_cut_off_fails_like_any_other(server, path, message):
    url, _ = server
    source = vibepulse.ServerSource(Config(server=url + path), TIMEZONE)
    with pytest.raises(ReportError, match=message):
        source.days("claude", date(2026, 12, 1))


def test_a_server_on_this_computer_is_not_asked_through_a_proxy(server, token_file, monkeypatch):
    url, requests = server
    for name in ("no_proxy", "NO_PROXY"):
        monkeypatch.delenv(name, raising=False)
    # Nothing listens there, so a request through the proxy fails.
    monkeypatch.setenv("http_proxy", "http://127.0.0.1:1")

    vibepulse.ServerSource(Config(server=url, server_token_file=token_file), TIMEZONE).days(
        "claude", date(2026, 12, 1)
    )

    assert [authorization for _, authorization in requests] == ["Bearer secret"]


@pytest.mark.parametrize(
    ("limit", "message"),
    [("SERVER_ANSWER_SIZE_LIMIT", "too large"), ("SERVER_ANSWER_TIME_LIMIT", "did not finish")],
)
def test_an_answer_without_end_is_given_up(server, monkeypatch, limit, message):
    url, _ = server
    monkeypatch.setattr(vibepulse, limit, -1)
    with pytest.raises(ReportError, match=message):
        vibepulse.ServerSource(Config(server=url), TIMEZONE).days("claude", date(2026, 12, 1))


@pytest.mark.parametrize("text", ["secret\nnote", "secret\x00", "s\u00e9cret"])
def test_a_token_that_cannot_be_sent_is_not_repeated(tmp_path, text):
    path = tmp_path / "token"
    path.write_text(text)
    config = Config(server="http://127.0.0.1:1", server_token_file=str(path))
    with pytest.raises(ReportError, match="only the token") as error:
        vibepulse.ServerSource(config, TIMEZONE)
    assert "cret" not in str(error.value)


def test_a_token_is_not_sent_unencrypted_to_another_computer(token_file):
    config = Config(server="http://archive.example.com", server_token_file=token_file)
    with pytest.raises(ReportError, match="HTTPS"):
        vibepulse.ServerSource(config, TIMEZONE)
