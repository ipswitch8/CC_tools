# -*- coding: utf-8 -*-
"""junit-evidence.py -- the one judgement of a JUnit XML (GENERIC).

Used by the gate hook (phase-gate.sh) and by emit-gate-verdict.sh, through
pl_junit_check in pipeline-lib.sh, so that what a gate agent is told when it
submits is exactly what the hook will later decide.

    python junit-evidence.py <xml> [--target NAME]
                             [--baseline CURRENT BASE]...

Without a baseline the rule is the strict one: the file parses, tests > 0,
failures = 0, errors = 0, at least one testcase ran, and the target (if given)
is present and ran.

With one or more baselines ("known reds") a failing test is accepted when it is
listed in the baseline. A baseline is given as two files: CURRENT, the file as
it is in the working tree, and BASE, the same file as it was before the
pipeline started (the caller gets that from git). ONLY ENTRIES PRESENT IN BOTH
COUNT: an entry added during the pipeline is ignored, so a session cannot make
its own new failure "known". BASE may be "-" (no earlier version: nothing in
this baseline counts) or the same path as CURRENT (the caller vouches for it).

Baseline formats:
  text   one test per line; '#' starts a comment; blank lines ignored
  .json  a list, or an object with one of the keys known_reds, known_failures,
         expected_failures, tests; items are strings or objects with
         name / id / test
  .xml   a JUnit XML of the baseline run: its failing testcases are the list

A test is named as  classname.name  (as in the XML), or by its bare name.
'*' and '?' are wildcards.

Prints one line of JSON and exits 0 (acceptable), 1 (not), 2 (XML unreadable).
"""
import sys, json, re, io
import xml.etree.ElementTree as ET

CAP = 25


def out(d, code):
    sys.stdout.write(json.dumps(d, sort_keys=True) + "\n")
    sys.exit(code)


def read_text(path):
    with io.open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()


def ai(el, name):
    try:
        return int(float(el.get(name, "0") or "0"))
    except Exception:
        return 0


def is_run(tc):
    return tc.get("status", "run") == "run"


def is_failing(tc):
    return any(ch.tag in ("failure", "error") for ch in list(tc))


def ids(tc):
    name = tc.get("name", "") or ""
    cls = tc.get("classname", "") or ""
    res = [name]
    if cls:
        res += [cls + "." + name, cls + "::" + name, cls + "/" + name]
    return [r for r in res if r]


def label(tc):
    cls = tc.get("classname", "") or ""
    name = tc.get("name", "") or ""
    return (cls + "." + name) if cls else name


def parse_baseline(path):
    """-> set of entries (strings). Unreadable -> empty set."""
    try:
        low = path.lower()
        if low.endswith(".xml"):
            root = ET.parse(path).getroot()
            return set(label(tc) for tc in root.iter("testcase") if is_failing(tc))
        text = read_text(path)
        if low.endswith(".json") or text.lstrip()[:1] in ("[", "{"):
            try:
                data = json.loads(text)
            except Exception:
                data = None
            if data is not None:
                if isinstance(data, dict):
                    for key in ("known_reds", "known_failures", "expected_failures", "tests"):
                        if isinstance(data.get(key), list):
                            data = data[key]
                            break
                    else:
                        data = []
                res = set()
                for item in data if isinstance(data, list) else []:
                    if isinstance(item, dict):
                        item = item.get("name") or item.get("id") or item.get("test") or ""
                    if isinstance(item, str) and item.strip():
                        res.add(item.strip())
                return res
        res = set()
        for line in text.splitlines():
            line = line.split(" #", 1)[0].strip()
            if not line or line.startswith("#"):
                continue
            res.add(line)
        return res
    except Exception:
        return set()


def matcher(entry):
    if "*" in entry or "?" in entry:
        rx = re.compile("^" + "".join(".*" if c == "*" else "." if c == "?" else re.escape(c) for c in entry) + "$")
        return lambda s: rx.match(s) is not None
    return lambda s: s == entry


def main(argv):
    if len(argv) < 2:
        out({"ok": False, "why": "usage"}, 2)
    xml_path = argv[1]
    target = ""
    pairs = []
    i = 2
    while i < len(argv):
        if argv[i] == "--target" and i + 1 < len(argv):
            target = argv[i + 1]; i += 2
        elif argv[i] == "--baseline" and i + 2 < len(argv):
            pairs.append((argv[i + 1], argv[i + 2])); i += 3
        else:
            i += 1

    try:
        root = ET.parse(xml_path).getroot()
    except Exception:
        out({"ok": False, "why": "the XML is missing or does not parse"}, 2)

    tf = te = tt = 0
    for ts in root.iter("testsuite"):
        tf += ai(ts, "failures"); te += ai(ts, "errors"); tt += ai(ts, "tests")
    cases = list(root.iter("testcase"))
    if tt == 0:      # single-suite / testsuites-only attributes
        tf += ai(root, "failures"); te += ai(root, "errors"); tt += ai(root, "tests")
    run_cases = [tc for tc in cases if is_run(tc)]

    res = {"tests": tt, "failures": tf, "errors": te, "baselines": len(pairs)}

    target_ok = True
    target_cases = []
    if target:
        target_cases = [tc for tc in cases if target in (tc.get("name"), (tc.get("classname", "") + "." + tc.get("name", "")))]
        target_ok = any(is_run(tc) for tc in target_cases)

    if not pairs:
        ok = (tf == 0 and te == 0 and tt > 0 and len(run_cases) > 0 and target_ok)
        if not ok:
            if tt == 0 or not run_cases: res["why"] = "no test ran"
            elif not target_ok:          res["why"] = "the target test is not in the XML or did not run"
            else:                        res["why"] = "%d failure(s), %d error(s), and no known-reds baseline applies" % (tf, te)
        res["ok"] = ok
        out(res, 0 if ok else 1)

    # ---- with a baseline ---------------------------------------------------
    entries = set(); ignored = set(); listed = 0
    for cur, base in pairs:
        c = parse_baseline(cur)
        listed += len(c)
        if base == "-":
            ignored |= c
            continue
        b = c if base == cur else parse_baseline(base)
        entries |= (c & b)
        ignored |= (c - b)
    matchers = [(e, matcher(e)) for e in sorted(entries)]

    def known(tc):
        cand = ids(tc)
        for e, m in matchers:
            if any(m(c) for c in cand):
                return e
        return None

    failing = [tc for tc in cases if is_failing(tc)]
    accepted = []; unexpected = []
    used = set()
    for tc in failing:
        e = known(tc)
        if e is None:
            unexpected.append(label(tc))
        else:
            accepted.append(label(tc)); used.add(e)
    passing = [tc for tc in run_cases if not is_failing(tc)]
    fixed = sorted(set(e for e, m in matchers if e not in used and any(m(c) for tc in passing for c in ids(tc))))
    # an entry that would have covered a failure, had it not been added during the pipeline
    late = sorted(set(e for e in ignored if any(matcher(e)(c) for tc in failing for c in ids(tc))))

    why = ""
    if tt == 0 or not run_cases:
        why = "no test ran"
    elif (tf + te) > 0 and not failing:
        why = "the XML counts %d failure(s) and %d error(s) but names no failing testcase, so they cannot be checked against the baseline" % (tf, te)
    elif unexpected:
        why = "%d failing test(s) not in the baseline" % len(unexpected)
        if late:
            why += " (%d of them are listed only in a baseline entry added after the pipeline started, which does not count)" % len(late)
    elif not passing:
        why = "every test that ran is a known red: nothing passed"
    elif target and not target_ok:
        why = "the target test is not in the XML or did not run"
    elif target and any(is_failing(tc) for tc in target_cases):
        why = "the target test itself failed; a known red cannot be the target"
    ok = (why == "")

    res.update({
        "ok": ok, "failing": len(failing),
        "accepted": accepted[:CAP], "accepted_count": len(accepted),
        "unexpected": unexpected[:CAP], "unexpected_count": len(unexpected),
        "fixed": fixed[:CAP], "fixed_count": len(fixed),
        "baseline_entries": len(entries), "listed_entries": listed,
        "ignored_entries": len(ignored), "late": late[:CAP],
    })
    if why:
        res["why"] = why
    out(res, 0 if ok else 1)


if __name__ == "__main__":
    main(sys.argv)
