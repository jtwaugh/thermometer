#!/usr/bin/env python3
"""End-to-end tests against the real thermometer, through the running dashboard service.

  ./test_device.py    takes about a minute, hands-off; it makes the alarm beep briefly
  ./test_device.py --range    only the range alarm; you warm probe 1 in your hand, then let go

No mocks: every setting is written over Bluetooth and then read back from the TP920.
Your units, beeper and alarms are saved first, and restored and re-checked at the end.
"""
import http.client, json, os, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = 8920


def call(method, path, body=None, **headers):
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=20)
    if body is not None:
        headers.setdefault("Content-Type", "application/json")
    c.request(method, path, None if body is None else json.dumps(body), headers)
    r = c.getresponse()
    data = r.read()
    c.close()
    return r.status, data


def state():
    return json.loads(call("GET", "/api/state")[1])


def post(what, **body):
    status, data = call("POST", "/api/" + what, body)
    data = json.loads(data)
    assert status == 200, f"{what} {body}: {status} {data.get('error')}"
    return data


def until(check, seconds, why):
    end = time.time() + seconds
    while True:
        s = state()
        if check(s):
            return s
        assert time.time() < end, why
        time.sleep(0.3)


def alarm(s, probe):
    return next(a for a in s["alarms"] if a["probe"] == probe)


def settings(s):
    return s["units"], s["beeper"], [a["raw"] for a in s["alarms"]]


def test_live_readings():
    first = state()["reading"]
    r = until(lambda s: s["reading"]["time"] > first["time"], 6, "no new reading in 6s")["reading"]
    assert abs(time.time() - r["time"]) < 6, "reading is stale"
    assert 0 < r["battery"] <= 100, f"battery {r['battery']}"
    temps = [t for t in r["probes"] if t is not None]
    assert temps, "no probe is plugged in"
    assert all(-20 < t < 300 for t in temps), f"implausible temperatures {temps}"
    return f"{temps} C, battery {r['battery']}%"


def test_units():
    # The temperature broadcast carries the units separately from the status reply.
    for u in ("C", "F"):
        assert post("units", units=u)["units"] == u
        until(lambda s: s["reading"]["units"] == u, 6, f"broadcast never switched to {u}")


def test_beeper():
    for on in (False, True):
        assert post("beeper", on=on)["beeper"] is on


def test_alarms():
    for p in (1, 2):
        other = alarm(state(), 3 - p)
        a = alarm(post("alarm", probe=p, mode="target", high=93.7), p)
        assert (a["mode"], a["high"]) == ("target", 93.7), a
        s = post("alarm", probe=p, mode="range", low=60.5, high=108.9)
        a = alarm(s, p)
        assert (a["mode"], a["low"], a["high"]) == ("range", 60.5, 108.9), a
        a = alarm(post("alarm", probe=p, mode="off"), p)
        assert (a["mode"], a["high"]) == ("off", 108.9), a
        assert alarm(state(), 3 - p) == other, "the other probe's alarm changed"


def test_backlight():
    post("backlight")
    return "acknowledged; only your eyes can confirm the light"


def test_alarm_rings_and_snoozes():
    # Saved settings aren't proof: the device also stores alarms on channels that never ring.
    post("beeper", on=True)
    plugged = [i for i, t in enumerate(state()["reading"]["probes"], 1) if t is not None]
    assert plugged, "no probe is plugged in"
    for p in plugged:
        now = state()["reading"]["probes"][p - 1]
        post("alarm", probe=p, mode="target", high=now - 5)
        until(lambda s: s["reading"]["ringing"] == [p], 8, f"probe {p} at {now} C never rang for a target of {now - 5:.1f} C")
        post("snooze")
        until(lambda s: s["reading"]["ringing"] == [], 8, f"snooze didn't stop probe {p}")
        post("alarm", probe=p, mode="off")
    skipped = [p for p in (1, 2) if p not in plugged]
    return "target alarm on probe %s rang and snoozed" % plugged + (f"; NOT TESTED: probe {skipped}, plug it in to test" if skipped else "")


def test_bad_requests_change_nothing():
    before = settings(state())
    for what, body in [("alarm", dict(probe=3, mode="off")), ("alarm", dict(probe=1, mode="target", high=999)),
                       ("alarm", dict(probe=1, mode="range", low=80, high=70)), ("alarm", dict(probe=1, mode="target")),
                       ("units", dict(units="K")), ("beeper", dict(on="yes"))]:
        assert call("POST", "/api/" + what, body)[0] == 400, f"accepted {what} {body}"
    assert call("POST", "/api/snooze", {}, Origin="http://evil.example")[0] == 403, "another website could control it"
    assert call("GET", "/api/state", Host="evil.example")[0] == 403, "accepted a foreign host name"
    post("snooze")
    assert settings(state()) == before, "settings changed"


def test_disconnect_stays_disconnected():
    assert post("disconnect")["connection"] == "off"
    end = time.time() + 12
    while time.time() < end:
        s = state()
        assert s["connection"] == "off", f"reconnected by itself: {s['connection']}"
        time.sleep(0.5)
    post("connect")
    until(lambda s: s["connection"] == "connected", 45, "didn't connect again")


def test_dashboard_page():
    status, page = call("GET", "/")
    with open(os.path.join(HERE, "dashboard.html"), "rb") as f:
        assert status == 200 and page == f.read(), "served page differs from dashboard.html; restart with ./dashboard.sh stop, then ./dashboard.sh"


def test_range_alarm():
    # A range alarm only rings when the temperature moves out of the range, so this needs real heat.
    post("beeper", on=True)
    temp = lambda s: s["reading"]["probes"][0]
    ringing = lambda s: s["reading"]["ringing"] == [1]
    now = temp(state())
    assert now is not None, "plug in probe 1"
    high = round(now + 3, 1)
    post("alarm", probe=1, mode="range", low=now - 15, high=high)
    print(f"\n      Hold the tip of probe 1 in your hand. It's {now} C and should ring above {high} C (60s)...", flush=True)
    until(lambda s: ringing(s) or temp(s) > high + 2, 60, f"probe 1 never got well past {high} C")
    until(ringing, 6, f"HIGH limit {high} C never rang; probe reached {temp(state())} C")
    post("snooze")
    now = temp(state())
    low = round(now - 1.5, 1)
    post("alarm", probe=1, mode="range", low=low, high=now + 30)
    print(f"      High limit rang. Now let go. It's {now} C and should ring as it cools to {low} C (90s)...", flush=True)
    until(lambda s: ringing(s) or temp(s) < low - 1, 90, f"probe 1 never cooled well past {low} C")
    until(ringing, 6, f"LOW limit {low} C never rang; probe fell to {temp(state())} C")
    post("snooze")
    return "rang at both limits"


def main():
    tests = [test_live_readings, test_units, test_beeper, test_alarms, test_backlight, test_alarm_rings_and_snoozes,
             test_bad_requests_change_nothing, test_dashboard_page, test_disconnect_stays_disconnected]
    if "--range" in sys.argv:
        tests = [test_range_alarm]
    subprocess.run([os.path.join(HERE, "dashboard.sh"), "start"], check=True, stdout=subprocess.DEVNULL)
    if state()["connection"] in ("off", "choosing"):
        sys.exit("FAIL  the dashboard isn't connected to a thermometer. Click Connect thermometer there first")
    try:
        saved = settings(until(lambda s: s["connection"] == "connected" and s.get("reading"), 45, ""))
    except AssertionError:
        sys.exit(f"FAIL  can't reach the thermometer: {state()['problem']}")
    failed = 0
    try:
        for t in tests:
            start = time.time()
            try:
                note, ok = t() or "", True
            except Exception as e:
                note, ok = f"{type(e).__name__}: {e}", False
            failed += not ok
            print(f"{'pass' if ok else 'FAIL'}  {t.__name__[5:].replace('_', ' ')} ({time.time() - start:.1f}s) {note}", flush=True)
    finally:
        try:
            until(lambda s: s["connection"] == "connected", 30, "thermometer not connected")
            post("units", units=saved[0])
            post("beeper", on=saved[1])
            for p, raw in enumerate(saved[2], 1):
                post("alarm", probe=p, mode="restore", raw=raw)
            assert settings(state()) == saved
            print("pass  your settings are restored")
        except Exception as e:
            failed += 1
            print(f"FAIL  could not restore your settings {saved}: {e}")
    print("All passed" if not failed else f"{failed} failed")
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
