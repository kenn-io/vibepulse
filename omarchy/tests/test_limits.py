import json
import os
import signal
import subprocess
import sys
from pathlib import Path

import pytest

import vibepulse
from vibepulse import DAY, HOUR, NoLimits, ReportError, UsedTheModel

NOW = 1_800_000_000.0


def week(used, resets_in=5 * DAY):
    return vibepulse.limit_window(
        scope=None, used=used, duration=7 * DAY, resets_at=NOW + resets_in, as_of=NOW
    )


def summary(reading):
    return [(w["name"], round(w["left"], 3), w["resetsAt"]) for w in reading["windows"]]


def finished(output, status=0):
    return subprocess.CompletedProcess([], status, output.encode(), b"")


def test_the_estimate_uses_the_average_speed_since_the_window_started():
    # Two days into the week.
    assert week(50)["runsOutAt"] == NOW + 2 * DAY
    assert (week(28)["runsOutAt"], week(28)["lasts"]) == (None, True)
    assert week(0)["lasts"]
    assert (week(100)["runsOutAt"], week(100)["lasts"]) == (None, False)
    assert week(50)["paceLeft"] == pytest.approx(500 / 7)


def test_there_is_no_estimate_without_enough_to_go_on():
    unknown_length = vibepulse.limit_window(
        scope=None, used=50, duration=None, resets_at=NOW + 60, as_of=NOW
    )
    for window in (week(2, resets_in=7 * DAY - HOUR), unknown_length):
        assert (window["paceLeft"], window["runsOutAt"], window["lasts"]) == (None, None, False)


def test_codex_limits_are_found_among_notifications_with_the_main_limit_first():
    limits = {
        "a_side": {
            "limitName": "Spark",
            "primary": {"usedPercent": 1, "windowDurationMins": 1440, "resetsAt": None},
        },
        "codex": {
            "primary": {"usedPercent": 24, "windowDurationMins": 300, "resetsAt": NOW + 3600},
            "secondary": {"usedPercent": 60, "windowDurationMins": 10080, "resetsAt": NOW + 86400},
        },
    }
    answer = json.dumps({"id": 2, "result": {"rateLimitsByLimitId": limits}})
    output = f'{{"id":1,"result":{{}}}}\n{{"method":"account/updated"}}\n{answer}\n{{"par'

    message = vibepulse.codex_answer(output.encode())

    assert summary(vibepulse.parse_codex(message, NOW)) == [
        ("5-hour", 76, NOW + 3600),
        ("Weekly", 40, NOW + 86400),
        ("Spark 1-day", 99, None),
    ]


def test_codex_reason_is_shown_when_it_refuses():
    with pytest.raises(ReportError, match="authentication required"):
        vibepulse.parse_codex({"id": 2, "error": {"message": "authentication required"}}, NOW)


@pytest.mark.parametrize("used", ["NaN", None, {}])
def test_a_limit_without_a_real_percentage_is_not_shown_as_full_or_empty(used):
    limits = {"primary": {"usedPercent": used}}
    with pytest.raises(ReportError, match="can't read"):
        vibepulse.parse_codex({"id": 2, "result": {"rateLimits": limits}}, NOW)


def claude_config(cached_for):
    return json.dumps(
        {
            "oauthAccount": {"accountUuid": "me"},
            "cachedUsageUtilization": {
                "accountUuid": cached_for,
                "fetchedAtMs": NOW * 1000,
                "utilization": {
                    "limits": [
                        {"kind": "session", "percent": 40, "resets_at": "2027-01-15T09:00:00Z"},
                        {"kind": "weekly_all", "percent": 15, "percent_precise": 14.3},
                        {
                            "kind": "weekly_scoped",
                            "percent": 0,
                            "scope": {"model": {"display_name": "Opus"}},
                        },
                    ]
                },
            },
        }
    )


def test_claude_limits_keep_the_time_they_were_fetched():
    reading = vibepulse.parse_claude_config(claude_config("me"))

    assert reading["asOf"] == NOW
    assert summary(reading) == [
        ("5-hour", 60, NOW + 3600),
        ("Weekly", 85.7, None),
        ("Opus weekly", 100, None),
    ]


def test_claude_limits_saved_for_another_account_are_ignored():
    with pytest.raises(NoLimits):
        vibepulse.parse_claude_config(claude_config("other"))


def test_a_claude_turn_is_noticed_even_when_it_failed():
    vibepulse.check_claude_answer(finished('[{"type":"system"},{"type":"result","num_turns":0}]'))
    with pytest.raises(UsedTheModel):
        vibepulse.check_claude_answer(finished('{"num_turns":1,"is_error":true}', status=1))
    with pytest.raises(ReportError, match="can't read"):
        vibepulse.check_claude_answer(finished("Usage: 5%"))


def test_an_exhausted_antigravity_limit_is_shown_from_its_text_row():
    groups = [
        {
            "name": "Gemini Models",
            "buckets": [
                {"name": "Weekly", "window": "weekly", "reset_time": "2027-01-16T08:00:00Z"},
                {"name": "Five Hour", "window": "5h", "remaining_fraction": 0.25},
            ],
        },
        {"name": "Other", "buckets": [{"name": "Weekly", "window": "weekly"}]},
    ]
    output = json.dumps(
        {
            "response": "Gemini Models\tWeekly\t0%\t2027-01-16T08:00:00Z\nOther\tWeekly\tNaN%\t\n",
            "command": {"data": {"groups": groups}},
        }
    )

    assert summary(vibepulse.parse_antigravity(output, NOW)) == [
        ("Gemini weekly", 0, NOW + 86400),
        ("Gemini 5-hour", 25, None),
    ]


def test_input_stays_open_until_the_tool_answers(tmp_path):
    # Like `codex app-server`: prints other messages first, and stops when its input closes, even
    # with an answer pending. It answers only once the caller has seen the first message.
    tool = """\
import os, select, sys
seen = os.open(sys.argv[1], os.O_RDWR)
question = sys.stdin.readline().strip()
print("starting", flush=True)
select.select([seen, sys.stdin], [], [])
if select.select([sys.stdin], [], [], 0)[0]:
    sys.exit("input closed too early")
print("answer to", question, flush=True)
print("closed" if sys.stdin.read() == "" else "more input")
"""
    seen = tmp_path / "seen"
    os.mkfifo(seen)

    def is_answered(output):
        if b"answer" in output:
            return True
        seen.write_bytes(b"1")
        return False

    result = vibepulse.run_tool(
        [sys.executable, "-c", tool, str(seen)],
        time_limit=60,
        request=b"limits\n",
        is_answered=is_answered,
    )
    assert result.stdout == b"starting\nanswer to limits\nclosed\n"


@pytest.mark.parametrize(
    ("provider", "command", "script", "kind", "message"),
    [
        (
            "codex",
            "codex",
            """echo '{"id":2,"error":{"code":-32600,"message":"authentication required"}}'""",
            "signedOut",
            "authentication required",
        ),
        (
            "codex",
            "codex",
            """echo '{"id":2,"error":{"code":-32603,"message":"backend unavailable"}}'""",
            "failed",
            "backend unavailable",
        ),
        (
            "antigravity",
            "agy",
            "echo 'Error: Please Sign in to view account usage.' >&2; exit 1",
            "signedOut",
            "Please Sign in to view account usage.",
        ),
        (
            "antigravity",
            "agy",
            "echo 'Error: network unreachable' >&2; exit 1",
            "failed",
            "network unreachable",
        ),
        ("claude", "claude", "echo 'Sign in first' >&2; exit 1", "signedOut", "Sign in first"),
        (
            "claude",
            "claude",
            "echo 'You have used 5%'",
            "noAnswer",
            "This version of claude reports limits in a format VibePulse can't read.",
        ),
        (
            "antigravity",
            "agy",
            "echo 'Here is a poem'",
            "noAnswer",
            "This version of agy reports limits in a format VibePulse can't read.",
        ),
        (
            "codex",
            "codex",
            "echo '{}'",
            "failed",
            "This version of codex reports limits in a format VibePulse can't read.",
        ),
    ],
)
def test_the_kind_of_a_failure_decides_what_happens_next(
    tmp_path, provider, command, script, kind, message
):
    tool = tmp_path / ".local/bin" / command
    tool.parent.mkdir(parents=True)
    tool.write_text(f"#!/bin/sh\n{script}\n")
    tool.chmod(0o755)

    result = subprocess.run(
        [sys.executable, vibepulse.__file__, "limits", provider],
        env={**os.environ, "HOME": str(tmp_path)},
        stdout=subprocess.PIPE,
        check=False,
    )

    assert json.loads(result.stdout) == {"error": {"kind": kind, "message": message}}


def test_stopping_the_helper_stops_the_tool(tmp_path):
    alive = tmp_path / "alive"
    os.mkfifo(alive)
    tool = tmp_path / ".local/bin/agy"
    tool.parent.mkdir(parents=True)
    # Holds the pipe open for as long as it runs.
    tool.write_text(f"#!/bin/sh\nexec 3>'{alive}'\necho started >&3\nexec sleep 600\n")
    tool.chmod(0o755)
    helper = subprocess.Popen(
        [sys.executable, Path(vibepulse.__file__), "limits", "antigravity"],
        env={**os.environ, "HOME": str(tmp_path)},
    )
    with open(alive) as pipe:
        assert pipe.readline() == "started\n"
        helper.send_signal(signal.SIGTERM)
        # Reaches the end only when the tool is gone.
        assert pipe.read() == ""
    helper.wait()
