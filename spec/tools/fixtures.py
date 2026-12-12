#!/usr/bin/env python3
"""Write the fixtures of the race protocol from the layout in ../README.md.

It shares no code with any implementation, so the two check each other.

    fixtures.py          write spec/fixtures/*.json
    fixtures.py --check  fail when a file there is not what would be written
"""

import json
import struct
import sys
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "fixtures"
VERSION = 1
RELAY = 0xFF
RACE = b"0123456789abcdef"
BLOCK_BYTES = 0xC44
PIECE = 1100

KINDS = {
    "hello": 0x01, "refuse": 0x02, "player-data": 0x03, "race": 0x04, "ready": 0x05,
    "start": 0x06, "input": 0x10, "peer-input": 0x11, "frames": 0x12, "state-hash": 0x13,
    "keep-alive": 0x14, "quit": 0x20, "dropped": 0x21, "result": 0x22, "closed": 0x23,
}
CONTROL = {k for k, v in KINDS.items() if v < 0x10 or v >= 0x20}
MISMATCHES = ["simulation", "content", "settings", "pick", "event", "player-data", "opening"]
PROFILES = {"play": 1, "test": 2}
DELIVERIES = {"forwarded": 1, "framed": 2}
MODES = ["race", "slope-style", "half-pipe", "big-air", "rival-time", "rival-points"]
OUTCOMES = ["finished", "did-not-finish", "riding", "quit", "dropped"]
DEPARTURES = ["quit", "silent", "bad-packets"]
VERDICTS = ["agreed", "unconfirmed", "disputed", "no-result", "refused", "left", "silent"]


def fnv(data, h=0xCBF29CE484222325):
    for b in data:
        h = ((h ^ b) * 0x100000001B3) % 2**64
    return h


def wide(v):
    """64-bit numbers are text in the fixtures: many JSON readers round them."""
    return f"0x{v:016x}"


def u64(text):
    return struct.pack("<Q", int(text, 16))


# ---- the messages -----------------------------------------------------------


def identity(m):
    return bytes.fromhex(m["simulation"]) + bytes.fromhex(m["content"]) + u64(m["settings"])


def pick(m):
    kind, value = next(iter(m["loadout"].items()))
    value = struct.pack("<Q", value) if kind == "preset" else u64(value)
    return bytes([m["character"], ["preset", "block"].index(kind)]) + value


def sample(values, before=None):
    if values == before:
        return b"\xff"
    mask = sum(1 << i for i, v in enumerate(values) if v)
    return bytes([len(values)]) + mask.to_bytes(3, "little") + bytes(v for v in values if v)


def samples(m):
    out = struct.pack("<IB", m["first_tick"], len(m["samples"]))
    before = None
    for s in m["samples"]:
        out += sample(s, before)
        before = s
    return out


def frames(m):
    out = struct.pack("<IiB", m["first_tick"], m["lead"], len(m["frames"]))
    before = [None] * 6
    for f in m["frames"]:
        now = [f["samples"].get(str(slot)) for slot in range(6)]
        out += bytes([sum(1 << i for i, s in enumerate(now) if s is not None)])
        out += bytes([sum(1 << i for i in f["filled"])])
        for s, b in zip(now, before):
            if s is not None:
                out += sample(s, b)
        before = now
    return out


def race(m):
    out = identity(m)
    out += struct.pack("<BBH", PROFILES[m["profile"]], DELIVERIES[m["delivery"]], m["tick_rate"])
    out += bytes([m["ticks_per_sample"], m["channels"], m["course"], MODES.index(m["mode"])])
    out += struct.pack("<HBB", m["rules"], m["ranked"], m["difficulty"])
    out += bytes([len(m["cpus"])]) + bytes(m["cpus"]) + struct.pack("<6I", *m["random"])
    out += bytes([len(m["humans"])])
    for h in m["humans"]:
        out += u64(h["persona"]) + pick(h)
    return out


def state(m):
    return struct.pack("<I", m["ticks"]) + u64(m["hash"])


def result(m):
    out = state(m) + bytes([len(m["standings"])])
    for s in m["standings"]:
        out += struct.pack("<BIi", OUTCOMES.index(s["outcome"]), s["finish_tick"], s["score"])
    return out


BODIES = {
    "hello": lambda m: identity(m) + bytes([m["fast_math"]]) + pick(m),
    "refuse": lambda m: bytes([MISMATCHES.index(m["why"]) + 1]),
    "player-data": lambda m: bytes([m["slot"], m["piece"]]) + bytes.fromhex(m["bytes"]),
    "race": race,
    "ready": lambda m: u64(m["race"]) + u64(m["opening"]),
    "start": lambda m: struct.pack("<I", m["at"]),
    "input": samples,
    "peer-input": lambda m: bytes([m["slot"]]) + samples(m),
    "frames": frames,
    "state-hash": state,
    "keep-alive": lambda m: b"",
    "quit": lambda m: b"",
    "dropped": lambda m: struct.pack("<BIB", m["slot"], m["tick"], DEPARTURES.index(m["reason"])),
    "result": result,
    "closed": lambda m: bytes([
        VERDICTS.index(m["verdict"]),
        MISMATCHES.index(m["why"]) + 1 if m["verdict"] == "refused" else 0,
    ]),
}


def encode(p):
    echo = p["echo"] or {"sent": 0, "held": 0xFFFFFFFF}
    return (
        b"S3NP" + struct.pack("<HBB", VERSION, KINDS[p["kind"]], p["sender"])
        + bytes.fromhex(p["race"]) + bytes([p["number"], p["received"]])
        + struct.pack("<4I", p["need_tick"], p["sent"], echo["sent"], echo["held"])
        + BODIES[p["kind"]](p["message"])
    )


def packet(kind, sender, message=None, **fields):
    p = {
        "race": RACE.hex(), "sender": sender, "number": int(kind in CONTROL), "received": 0,
        "need_tick": 0, "sent": 0, "echo": None, "kind": kind, "message": message or {},
    }
    return p | fields


# ---- values the fixtures share ----------------------------------------------

BLOCK = bytes(i % 251 for i in range(BLOCK_BYTES))
IDENTITY = {"simulation": "b1" * 32, "content": "d1" * 32, "settings": wide(0x0123456789ABCDEF)}
PRESET = {"preset": 0}
RANDOM = [0x11111111, 0x22222222, 0x33333333, 0x44444444, 0x55555555, 0xDEADBEEF]


def hello(character, loadout=PRESET, **changes):
    return IDENTITY | {"fast_math": False, "character": character, "loadout": loadout} | changes


def described(**changes):
    humans = [
        {"persona": wide(0xA11CE), "character": 3, "loadout": PRESET},
        {"persona": wide(0xB0B), "character": 7, "loadout": PRESET},
    ]
    return IDENTITY | {
        "profile": "play", "delivery": "forwarded", "tick_rate": 120, "ticks_per_sample": 3,
        "channels": 10, "course": 5, "mode": "race", "rules": 0, "ranked": False,
        "difficulty": 1, "cpus": [], "random": RANDOM, "humans": humans,
    } | changes


def digest(m, race_id=RACE):
    return wide(fnv(race_id + race(m)))


def pad(*pressed):
    """A 10-channel pad, from (channel, value) pairs."""
    values = [0] * 10
    for channel, value in pressed:
        values[channel] = value
    return values


STATE = {"ticks": 18060, "hash": wide(0xFEEDFACECAFEF00D)}


def standing(outcome, finish_tick=0, score=0):
    return {"outcome": outcome, "finish_tick": finish_tick, "score": score}


# ---- packets.json -----------------------------------------------------------

LAST = 2**24 - 1
FULL = [9] * 24


def filler():
    """Frames that take every byte a packet has for them: 1134 less 9."""
    def frame(*slots):
        return {"samples": {str(i): s for i, s in enumerate(slots)}, "filled": []}

    # 24 channels take 28 bytes, so six different ones and two masks are 170.
    frames = [frame(*[[9 + n] * 24] * 6) for n in range(6)]
    # 105 are left: 2 + 2 * 28, then 2 + 28 + (4 + 13).
    return {"first_tick": 0, "lead": 0, "frames": frames + [
        frame(FULL, FULL), frame([1] * 24, [1] * 13 + [0] * 11)]}


LARGEST = filler()


def packets():
    middle = {"need_tick": 258, "sent": 0x11223344, "echo": {"sent": 0x55667788, "held": 900}}
    held = pad((0, 255), (9, 127))
    both = {"0": held, "1": pad()}
    cpus = described(
        profile="test", delivery="framed", tick_rate=60, ticks_per_sample=1, channels=24,
        course=15, mode="rival-time", rules=0x3FF, difficulty=2, cpus=[0, 9, 4],
        humans=[
            {"persona": wide(1), "character": 9, "loadout": {"block": wide(fnv(BLOCK))}},
            {"persona": wide(2**64 - 1), "character": 0, "loadout": {"preset": 65535}},
            {"persona": wide(0), "character": 3, "loadout": PRESET},
        ],
    )
    valid = [
        ("hello-first-packet", packet("hello", 0, hello(3))),
        ("hello-with-a-block", packet(
            "hello", 5, hello(9, {"block": wide(fnv(BLOCK))}, fast_math=True), **middle)),
        ("refuse", packet("refuse", 1, {"why": "settings"}, number=2, received=1, **middle)),
        ("player-data-to-the-relay", packet(
            "player-data", 0, {"slot": 0, "piece": 2, "bytes": BLOCK[2 * PIECE:].hex()},
            number=4, **middle)),
        ("player-data-from-the-relay", packet(
            "player-data", RELAY, {"slot": 1, "piece": 2, "bytes": BLOCK[2 * PIECE:].hex()},
            number=4, received=4, **middle)),
        ("race", packet("race", RELAY, described(), received=1, **middle)),
        ("race-ranked", packet("race", RELAY, described(ranked=True, rules=0x1C0), **middle)),
        ("race-of-a-test", packet("race", RELAY, cpus, **middle)),
        *((f"race-{mode}", packet("race", RELAY, described(mode=mode)))
          for mode in ("slope-style", "half-pipe", "big-air", "rival-points")),
        ("ready", packet("ready", 1, {"race": digest(described()), "opening": wide(7)},
                         number=2, received=1, **middle)),
        ("start", packet("start", RELAY, {"at": 0x11423344}, number=2, received=2, **middle)),
        ("input", packet("input", 0, {"first_tick": 300, "samples": [
            held, held, held, pad((0, 255), (9, 130)), pad(), pad()]}, received=2, **middle)),
        ("peer-input", packet("peer-input", RELAY, {
            "slot": 1, "first_tick": 297, "samples": [pad((4, 1))]}, received=2, **middle)),
        ("frames", packet("frames", RELAY, {"first_tick": 600, "lead": -1500, "frames": [
            {"samples": both, "filled": []},
            {"samples": both, "filled": [1]},
            {"samples": {"0": pad((0, 254)), "1": pad()}, "filled": [0, 1]},
            {"samples": {"0": pad()}, "filled": []},
            {"samples": {"0": pad(), "1": pad()}, "filled": []},
        ]}, received=2, **middle)),
        ("state-hash", packet("state-hash", 1, STATE, received=2, **middle)),
        ("keep-alive", packet("keep-alive", RELAY, received=2, **middle)),
        ("quit", packet("quit", 1, number=3, received=2, **middle)),
        ("dropped", packet("dropped", RELAY, {"slot": 1, "tick": 660, "reason": "silent"},
                           number=3, received=2, **middle)),
        ("result", packet("result", 0, STATE | {"standings": [
            standing("finished", 18001, 4150), standing("dropped", 0, -1),
            standing("did-not-finish"), standing("riding"), standing("quit"),
        ]}, number=3, received=2, **middle)),
        ("closed", packet("closed", RELAY, {"verdict": "unconfirmed"},
                          number=4, received=3, **middle)),
        # Every tick as late, and every number as large, as it can be.
        ("need-tick-at-its-limit", packet("keep-alive", 5, need_tick=LAST, received=255,
                                          sent=2**32 - 1, echo={"sent": 0, "held": 2**32 - 2})),
        ("input-at-its-limit", packet("input", 0, {"first_tick": LAST, "samples": [pad()] * 64})),
        ("frames-at-their-limit", packet("frames", RELAY, {
            "first_tick": LAST, "lead": -2**31, "frames": [{"samples": both, "filled": []}] * 64})),
        ("peer-input-of-slot-5", packet("peer-input", RELAY, {
            "slot": 5, "first_tick": 0, "samples": [pad()]})),
        ("dropped-at-its-limit", packet("dropped", RELAY, {
            "slot": 5, "tick": LAST, "reason": "bad-packets"}, number=255)),
        ("result-at-its-limit", packet("result", 0, {"ticks": LAST, "hash": wide(0), "standings": [
            standing("finished", LAST, 2**31 - 1), standing("finished", 1, -2**31)]})),
        ("as-large-as-a-packet-can-be", packet("frames", RELAY, LARGEST)),
        ("closed-agreed", packet("closed", RELAY, {"verdict": "agreed"})),
        ("closed-disputed", packet("closed", RELAY, {"verdict": "disputed"})),
        ("closed-no-result", packet("closed", RELAY, {"verdict": "no-result"})),
        ("closed-left", packet("closed", RELAY, {"verdict": "left"})),
        ("closed-silent", packet("closed", RELAY, {"verdict": "silent"})),
        ("closed-refused", packet("closed", RELAY, {"verdict": "refused", "why": "opening"},
                                  number=2, received=2, **middle)),
    ]
    by_name = {name: encode(p) for name, p in valid}
    assert len(by_name) == len(valid)

    def changed(name, at, new):
        b = bytearray(by_name[name])
        b[at:at + len(new)] = new
        return bytes(b)

    def broken(kind, sender, message, **fields):
        return encode(packet(kind, sender, message, **fields))

    ranked = {"ranked": True, "rules": 0x1C0}
    one = [pad((0, 1))]
    assert len(by_name["as-large-as-a-packet-can-be"]) == 1176
    past = {"first_tick": LAST + 1}
    frame = {"samples": {"0": pad()}, "filled": []}
    invalid = [
        ("empty", b"", "length"),
        ("only-a-header", by_name["refuse"][:42], "length"),
        ("a-byte-too-many", by_name["quit"] + b"\0", "length"),
        ("a-byte-missing", by_name["race"][:-1], "length"),
        ("too-large", by_name["keep-alive"] + bytes(1176), "length"),
        ("another-protocol", changed("hello-first-packet", 0, b"X"), "magic"),
        ("version-0", changed("hello-first-packet", 4, b"\0"), "version"),
        ("version-2", changed("hello-first-packet", 4, b"\x02"), "version"),
        # What follows the version belongs to that version and is not looked at.
        ("version-2-with-another-layout", b"S3NP\x02\x00" + bytes(40), "version"),
        ("unknown-kind", changed("keep-alive", 6, b"\x15"), "kind"),
        ("start-from-a-player", changed("start", 7, b"\0"), "sender"),
        ("input-from-the-relay", changed("input", 7, b"\xff"), "sender"),
        ("sender-6", changed("input", 7, b"\x06"), "sender"),
        ("control-without-a-number", changed("ready", 24, b"\0"), "value"),
        ("input-with-a-number", changed("input", 24, b"\x01"), "value"),
        ("needed-tick-past-the-last", changed("ready", 26, b"\0\0\0\x01"), "value"),
        ("held-without-an-echo", changed("hello-first-packet", 34, b"\x01"), "value"),
        ("mismatch-0", changed("refuse", 42, b"\0"), "value"),
        ("mismatch-8", changed("refuse", 42, b"\x08"), "value"),
        ("piece-3", changed("player-data-to-the-relay", 43, b"\x03"), "value"),
        ("piece-of-slot-6", changed("player-data-to-the-relay", 42, b"\x06"), "value"),
        ("piece-too-short", by_name["player-data-to-the-relay"][:-1], "length"),
        ("character-10", broken("hello", 0, hello(10)), "value"),
        ("loadout-kind-2", changed("hello-first-packet", 116, b"\x02"), "value"),
        ("preset-65536", changed("hello-first-packet", 119, b"\x01"), "value"),
        ("unknown-flag", changed("hello-first-packet", 114, b"\x02"), "value"),
        ("a-sample-of-no-channels", broken("input", 0, {
            "first_tick": 0, "samples": [[]]}), "value"),
        ("a-sample-of-25-channels", broken("input", 0, {
            "first_tick": 0, "samples": [[0] * 25]}), "value"),
        ("no-samples", broken("input", 0, {"first_tick": 0, "samples": []}), "value"),
        ("65-samples", broken("input", 0, {"first_tick": 0, "samples": one * 65}), "value"),
        ("first-tick-past-the-last", broken("input", 0, {
            "first_tick": 2**24, "samples": one}), "value"),
        # A repeated sample has one way to be written: the short one.
        ("a-repeated-sample-in-full", encode(packet("input", 0, {
            "first_tick": 0, "samples": one})).replace(b"\x00\x00\x00\x00\x01\x0a", b"\x00\x00\x00\x00\x02\x0a")
            + sample(one[0]), "value"),
        ("nothing-to-repeat", broken("input", 0, {"first_tick": 0, "samples": []})[:-1]
            + b"\x01\xff", "value"),
        ("a-frame-of-nobody", broken("frames", RELAY, {
            "first_tick": 0, "lead": 0, "frames": [{"samples": {}, "filled": []}]}), "value"),
        ("a-frame-filled-for-nobody", broken("frames", RELAY, {
            "first_tick": 0, "lead": 0,
            "frames": [{"samples": {"0": pad()}, "filled": [1]}]}), "value"),
        ("a-finish-without-a-tick", broken("result", 0, STATE | {
            "standings": [standing("finished"), standing("riding")]}), "value"),
        ("a-finish-tick-without-a-finish", broken("result", 0, STATE | {
            "standings": [standing("finished", 1), standing("riding", 1)]}), "value"),
        ("a-result-of-one", broken("result", 0, STATE | {
            "standings": [standing("finished", 1)]}), "value"),
        ("peer-input-of-slot-6", changed("peer-input", 42, b"\x06"), "value"),
        ("frames-past-the-last-tick", broken("frames", RELAY, past | {
            "lead": 0, "frames": [frame]}), "value"),
        ("no-frames", broken("frames", RELAY, {
            "first_tick": 0, "lead": 0, "frames": []}), "value"),
        ("65-frames", broken("frames", RELAY, {
            "first_tick": 0, "lead": 0, "frames": [frame] * 65}), "value"),
        ("hash-past-the-last-tick", broken("state-hash", 0, STATE | {"ticks": LAST + 1}), "value"),
        ("dropped-of-slot-6", changed("dropped", 42, b"\x06"), "value"),
        ("dropped-past-the-last-tick", changed("dropped", 43, b"\0\0\0\x01"), "value"),
        ("departure-3", changed("dropped", 47, b"\x03"), "value"),
        ("result-past-the-last-tick", broken("result", 0, {
            "ticks": LAST + 1, "hash": wide(0),
            "standings": [standing("finished", 1)] * 2}), "value"),
        ("a-finish-past-the-last-tick", broken("result", 0, STATE | {
            "standings": [standing("finished", LAST + 1), standing("riding")]}), "value"),
        ("sender-6-of-a-keep-alive", changed("keep-alive", 7, b"\x06"), "sender"),
        *((f"{v}-with-a-reason", changed(f"closed-{v}", 43, b"\x01"), "value")
          for v in ("disputed", "no-result", "left", "silent")),
        ("agreed-with-a-reason", changed("closed", 42, b"\0\x01"), "value"),
        ("refused-without-a-reason", changed("closed", 42, b"\x04\0"), "value"),
        ("verdict-7", changed("closed", 42, b"\x07\0"), "value"),
    ]
    for name, changes in {
        "play-at-60": {"tick_rate": 60},
        "play-with-1-tick-a-sample": {"ticks_per_sample": 1},
        "play-with-a-hard-computer": {"difficulty": 2},
        "play-with-unlimited-boost": {"rules": 1},
        "play-with-a-block": {"humans": [
            described()["humans"][0],
            {"persona": wide(2), "character": 7, "loadout": {"block": wide(1)}}]},
        "play-of-three": {"humans": cpus["humans"]},
        "the-same-player-twice": {"humans": [described()["humans"][0]] * 2},
        "the-same-player-twice-of-three": {
            "profile": "test", "humans": [cpus["humans"][i] for i in (0, 1, 0)]},
        "a-player-with-character-10": {"humans": [
            described()["humans"][0],
            {"persona": wide(2), "character": 10, "loadout": PRESET}]},
        "a-race-of-one": {"profile": "test", "humans": described()["humans"][:1]},
        "seven-riders": {"cpus": [0] * 5},
        "a-computer-rider-10": {"cpus": [10]},
        "rules-the-game-does-not-have": {"profile": "test", "rules": 0x400},
        "ranked-with-computer-riders": ranked | {"cpus": [1]},
        "ranked-with-other-rules": ranked | {"rules": 0x180},
        "ranked-test": ranked | {"profile": "test"},
        "channels-0": {"channels": 0},
        "channels-25": {"channels": 25},
        "tick-rate-29": {"profile": "test", "tick_rate": 29},
        "tick-rate-481": {"profile": "test", "tick_rate": 481},
        "0-ticks-a-sample": {"profile": "test", "ticks_per_sample": 0},
        "9-ticks-a-sample": {"profile": "test", "ticks_per_sample": 9},
    }.items():
        invalid.append((f"race-{name}", broken("race", RELAY, described(**changes)), "value"))
    return {
        "packets": [{"name": n, "hex": by_name[n], "packet": p} for n, p in valid],
        "invalid": [{"name": n, "hex": b, "error": e} for n, b, e in invalid],
    }


# ---- input.json -------------------------------------------------------------


def inputs():
    """One receiver, step by step: what it takes, and the tick it then needs."""
    a, b, c = pad((0, 255)), pad((1, 9)), pad()
    steps = [
        ("the first samples", 0, [a, a], "new", 6),
        ("the same packet again", 0, [a, a], "nothing", 6),
        ("one sample repeated, one new", 3, [a, b], "new", 9),
        ("an old part that overlaps and nothing new", 3, [a], "nothing", 9),
        ("after a gap", 12, [c], "nothing", 9),
        ("inside a sample", 10, [c], "unaligned", 9),
        ("another value for a tick that is here", 6, [c, c], "conflict", 9),
        ("the right value for it, with more", 6, [b, c], "new", 12),
        ("up to the limit", 12, [c] * 6, "new", 30),
        ("past the limit", 30, [c], "too-far-ahead", 30),
        ("past the limit, with a part before it", 27, [c, c], "too-far-ahead", 30),
    ]
    return {"ticks_per_sample": 3, "limit": 30, "steps": [
        {"why": why, "first_tick": t, "samples": s, "result": r, "next": n}
        for why, t, s, r, n in steps]}


# ---- hashes.json ------------------------------------------------------------


def chain(states):
    """Each state's hash, over the one before it."""
    h, out = fnv(b""), []
    for n, s in enumerate(states):
        data = struct.pack("<QI6II", h, n, *s["random"], len(s["riders"]))
        for r in s["riders"]:
            data += struct.pack("<10f", *r["position"], *r["rotation"], *r["velocity"])
            data += struct.pack("<iiI", r["score"], r["finish_tick"], r["did_not_finish"])
        h = fnv(data)
        out.append({"ticks": n, "hash": wide(h)})
    return out


def hashes():
    rider = {"position": [1.0, -2.0, 3.5], "rotation": [0.0, 0.0, 0.5, 0.75],
             "velocity": [100.0, 0.0, -50.0], "score": 4150, "finish_tick": 0,
             "did_not_finish": False}
    moved = rider | {"position": [2.0, -2.0, 3.5], "score": -1, "finish_tick": 9,
                     "did_not_finish": True}
    states = [{"random": [1, 2, 3, 4, 5, 6], "riders": [rider, rider]},
              {"random": [2, 2, 3, 4, 5, 7], "riders": [rider, moved]},
              {"random": [2, 2, 3, 4, 5, 7], "riders": [moved, moved]}]
    return {
        "fnv1a": [{"text": t, "hash": wide(fnv(t.encode()))} for t in ("", "a", "foobar")],
        "races": [
            {"race": RACE.hex(), "digest": digest(described())},
            {"race": b"0123456789abcdeg".hex(), "digest": digest(described(), b"0123456789abcdeg")},
        ],
        "block": {"rule": "byte i is i mod 251", "bytes": BLOCK_BYTES, "hash": wide(fnv(BLOCK))},
        "states": [s | h for s, h in zip(states, chain(states))],
    }


# ---- lobby.json -------------------------------------------------------------


def lobby():
    both = "forwarded,framed"
    cases = [
        ("a stock server", None, None, False, "stock"),
        ("one that was not stock before", None, None, True, "changed"),
        ("capabilities without a version", None, both, False, "stock"),
        ("this version", "1", both, False, "race:forwarded,framed"),
        ("this version among others", "1,2", "framed", True, "race:framed"),
        ("a word nobody knows", "1", "teleport,forwarded", False, "race:forwarded"),
        ("only unknown words", "1", "teleport", False, "server-too-old"),
        ("no capabilities", "1", None, False, "server-too-old"),
        ("a newer server", "2,3", both, False, "game-too-old"),
        ("an older server", "0", both, False, "server-too-old"),
        ("an older and a newer version", "0,2", both, False, "game-too-old"),
        ("11 is not 1", "11", both, False, "game-too-old"),
        ("not a number", "1,x", both, False, "unreadable"),
        ("an empty field", "", both, False, "unreadable"),
    ]
    return {"cases": [
        {"why": why, "S3NP": v, "S3CAP": c, "known": known, "result": r}
        for why, v, c, known, r in cases]}


# ---- sessions.json ----------------------------------------------------------


class Script:
    """One end of a race, played step by step. Steps are at least 100 ms
    apart, so a control message that is not acknowledged is due again at
    every step."""

    def __init__(self, name, end, **setup):
        self.script = {"name": name, "end": end} | setup | {"steps": []}
        self.at = 0

    def step(self, action, value, result, phase, sending, at=None):
        self.at = self.at + 100 if at is None else at
        self.script["steps"].append({
            "at": self.at, action: value, "result": result, "phase": phase, "sending": sending})
        return self

    def get(self, p, result, phase, sending, at=None):
        p = p | {"sent": (self.at + 100 if at is None else at) * 1000}
        step = {"hex": encode(p), "kind": p["kind"]}
        if self.script["end"] == "relay":
            step["from"] = p["sender"]
        return self.step("receive", step, result, phase, sending, at)

    def do(self, action, phase, sending, at=None, result="ok", **values):
        return self.step("do", {"action": action} | values, result, phase, sending, at)

    def wait(self, at, phase, sending):
        return self.do("nothing", phase, sending, at)


def ready(sender, number=2, received=1, opening=7, m=None):
    return packet("ready", sender, {"race": digest(m or described()), "opening": wide(opening)},
                  number=number, received=received)


def ended(ticks, *standings, h=99):
    return {"ticks": ticks, "hash": wide(h), "standings": list(standings)}


def player_scripts():
    r = packet("race", RELAY, described(), received=1)
    start = packet("start", RELAY, {"at": 2_400_000}, number=2, received=2)
    finish = ended(0, standing("riding"), standing("quit"))
    quit_0 = {"slot": 1, "tick": 0, "reason": "quit"}

    def player(name, character=3, **changes):
        s = Script(name, "player", slot=0, race=RACE.hex(), hello=hello(character, **changes))
        return s.wait(100, "joining", "hello")

    def racing(name):
        s = player(name).get(r, "ok", "loading", None)
        s.do("loaded", "ready", "ready", opening=wide(7))
        return s.get(start, "ok", "racing", None)

    return [
        player("a race from the first packet to the last")
        .get(packet("keep-alive", RELAY), "ok", "joining", "hello")
        .get(r, "ok", "loading", None)
        .get(r, "ok", "loading", None)
        .do("loaded", "ready", "ready", opening=wide(7))
        .get(r, "ok", "ready", "ready")
        .get(start, "ok", "racing", None)
        .get(start, "ok", "racing", None)
        .get(packet("dropped", RELAY, quit_0, number=3, received=2), "ok", "racing", None)
        .do("finish", "reporting", "result", report=finish)
        .get(packet("keep-alive", RELAY, received=3), "ok", "reporting", None)
        .get(packet("closed", RELAY, {"verdict": "unconfirmed"}, number=4, received=3),
             "ok", "closed:unconfirmed", None)
        .get(packet("closed", RELAY, {"verdict": "unconfirmed"}, number=4, received=3),
             "ok", "closed:unconfirmed", None)
        .script,
        player("another build is refused by the player itself", simulation="b2" * 32)
        .get(r, "ok", "leaving", "refuse")
        .get(packet("closed", RELAY, {"verdict": "refused", "why": "simulation"},
                    number=2, received=2), "ok", "closed:refused", None)
        .script,
        player("a pick that was changed on the way is refused", character=4)
        .get(r, "ok", "leaving", "refuse")
        .script,
        player("the game does not have the course")
        .get(r, "ok", "loading", None)
        .do("refuse", "leaving", "refuse", why="event")
        .script,
        player("messages out of place change nothing")
        .get(packet("start", RELAY, {"at": 0}, received=1), "phase", "joining", None)
        .script,
        player("what the relay acknowledges has to have been sent")
        .get(packet("race", RELAY, described(), received=2), "acknowledgement", "joining",
             "hello")
        .get(packet("race", RELAY, described(), received=1, need_tick=3), "acknowledgement",
             "joining", "hello")
        .get(r, "ok", "loading", None)
        .script,
        player("another race's packet")
        .get(packet("race", RELAY, described(), received=1, race=b"0123456789abcdeg".hex()),
             "address", "joining", "hello")
        .script,
        player("a number used again for another message")
        .get(r, "ok", "loading", None)
        .get(packet("race", RELAY, described(course=6), received=1), "number", "loading", None)
        .get(packet("race", RELAY, described(course=6), number=3, received=1), "number",
             "loading", None)
        .get(packet("race", RELAY, described(course=6), number=2, received=1), "phase",
             "loading", None)
        .script,
        racing("the player itself is out")
        .get(packet("dropped", RELAY, {"slot": 0, "tick": 0, "reason": "silent"}, number=3,
                    received=2), "ok", "closed:out:silent", None)
        .script,
        racing("the player leaves, and the first answer is lost")
        .do("quit", "leaving", "quit")
        .wait(700, "leaving", "quit")
        .get(packet("dropped", RELAY, {"slot": 0, "tick": 0, "reason": "quit"}, number=3,
                    received=3), "ok", "closed:out:quit", None)
        .script,
        racing("a report the race can't have")
        .do("finish", "racing", None, result="report",
            report=ended(0, standing("riding"), standing("riding")))
        .do("finish", "racing", None, result="report",
            report=ended(0, standing("finished", 1), standing("finished", 1),
                         standing("finished", 1)))
        .do("finish", "racing", None, result="report",
            report=ended(3, standing("finished", 1), standing("finished", 1)))
        .script,
        player("nothing is heard for 10 seconds")
        .wait(9_900, "joining", "hello")
        .wait(10_000, "closed:link-lost", None)
        .script,
    ]


def relay_scripts():
    h0, h1 = packet("hello", 0, hello(3)), packet("hello", 1, hello(7, fast_math=True))
    event = {k: v for k, v in described().items() if k not in ("humans", *IDENTITY)}
    both = ended(6, standing("finished", 5, 100), standing("finished", 5, 200))
    neutral = [pad(), pad()]

    def relay(name):
        return Script(name, "relay", race=RACE.hex(), event=event,
                      personas=[wide(0xA11CE), wide(0xB0B)])

    def loading(name):
        return (relay(name).get(h0, "ok", "joining", [None, None])
                .get(h1, "ok", "loading", ["race", "race"]))

    def racing(name):
        return (loading(name).get(ready(0), "ok", "loading", [None, "race"])
                .get(ready(1), "ok", "racing", ["start", "start"])
                .get(packet("keep-alive", 0, received=2), "ok", "racing", [None, "start"])
                .get(packet("keep-alive", 1, received=2), "ok", "racing", [None, None]))

    def input(slot, received=2, first_tick=0, n=2, **fields):
        return packet("input", slot, {"first_tick": first_tick, "samples": neutral[:n]},
                      received=received, **fields)

    def raced(name):
        """Six ticks of both players' input; tick 0 is at 2,400 ms."""
        return (racing(name).get(input(0), "ok", "racing", [None, None], at=2_400)
                .get(input(1, need_tick=6), "ok", "racing", [None, None]))

    def report(slot, m, number=3, received=2):
        return packet("result", slot, m, number=number, received=received, need_tick=6)

    def closed(verdict):
        return f"closed:{verdict}"

    def say_closed(slot, received=3):
        return packet("keep-alive", slot, received=received, need_tick=6)

    late = packet("quit", 0, number=4, received=2, need_tick=6)
    quit_1 = packet("quit", 1, number=3, received=2, need_tick=6)
    other = ended(6, standing("finished", 5, 100), standing("finished", 5, 201))
    alone = ended(6, standing("riding", 0, 100), standing("quit"))
    return [
        raced("two finishes on the same tick, and the last packets are lost")
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(report(1, both), "ok", closed("agreed"), ["closed", "closed"])
        .get(say_closed(0), "ok", closed("agreed"), [None, "closed"])
        .get(report(1, both), "ok", closed("agreed"), [None, "closed"])
        .get(say_closed(1), "ok", closed("agreed"), [None, None])
        .script,
        relay("the Hello of one player is lost for a while")
        .get(h0, "ok", "joining", [None, None])
        .get(h0, "ok", "joining", [None, None], at=3_000)
        .get(h1, "ok", "loading", ["race", "race"], at=9_000)
        .get(h1, "ok", "loading", ["race", "race"])
        .script,
        relay("a player that never comes")
        .get(h0, "ok", "joining", [None, None], at=8_000)
        .wait(9_900, "joining", [None, None])
        .wait(10_000, closed("silent"), ["closed", "closed"])
        .script,
        relay("another build")
        .get(h0, "ok", "joining", [None, None])
        .get(packet("hello", 1, hello(7, simulation="b2" * 32)), "ok", closed("refused"),
             ["closed", "closed"])
        .script,
        relay("a loadout that people's races don't take")
        .get(h0, "ok", "joining", [None, None])
        .get(packet("hello", 1, hello(7, {"block": wide(fnv(BLOCK))})), "ok", "joining",
             [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 1, "bytes": BLOCK[:PIECE].hex()},
                    number=2), "conflict", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 0, "piece": 0, "bytes": BLOCK[:PIECE].hex()},
                    number=3), "address", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 0, "bytes": BLOCK[:PIECE].hex()},
                    number=4), "ok", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 1,
                                       "bytes": BLOCK[PIECE:2 * PIECE].hex()},
                    number=5), "ok", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 2, "bytes": BLOCK[2 * PIECE:].hex()},
                    number=6), "ok", closed("refused"), ["closed", "closed"])
        .script,
        loading("a player refuses")
        .get(packet("refuse", 1, {"why": "event"}, number=2, received=1), "ok",
             closed("refused"), ["race", "closed"])
        .script,
        loading("the loaded races differ")
        .get(ready(0), "ok", "loading", [None, "race"])
        .get(ready(1, opening=8), "ok", closed("refused"), ["closed", "closed"])
        .script,
        loading("ready for another race")
        .get(ready(0, m=described(course=6)), "conflict", "loading", [None, "race"])
        .script,
        loading("a player leaves before the start")
        .get(packet("quit", 0, number=2, received=1), "ok", closed("left"), ["closed", "race"])
        .script,
        raced("a player leaves in the race")
        .get(quit_1, "ok", "reporting", ["dropped", "dropped"])
        .get(report(0, alone, received=3), "ok", closed("unconfirmed"), ["closed", "dropped"])
        .script,
        raced("leaving after the report changes nothing")
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(late, "ok", "reporting", [None, None])
        .get(report(1, both), "ok", closed("agreed"), ["closed", "closed"])
        .script,
        raced("a report sent again after it was accepted")
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(report(0, both, number=4), "ok", "reporting", [None, None])
        .get(report(0, other, number=5), "conflict", "reporting", [None, None])
        .get(report(1, both), "ok", closed("agreed"), ["closed", "closed"])
        .get(report(1, other, number=4), "ok", closed("agreed"), ["closed", "closed"])
        .script,
        raced("the reports differ")
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(report(1, other), "ok", closed("disputed"), ["closed", "closed"])
        .script,
        raced("a report does not come")
        .get(report(0, both), "ok", "reporting", [None, None], at=3_000)
        .get(say_closed(1, received=2), "ok", "reporting", [None, None], at=9_000)
        .get(say_closed(0, received=2), "ok", "reporting", [None, None], at=9_100)
        .wait(12_900, "reporting", [None, None])
        .wait(13_000, closed("unconfirmed"), ["closed", "closed"])
        .script,
        raced("reports the race can't have")
        .get(report(0, ended(6, standing("finished", 5), standing("quit"))), "report",
             "racing", [None, None])
        .get(report(0, ended(6, standing("finished", 5), standing("riding")), number=4),
             "report", "racing", [None, None])
        .get(report(0, ended(9, standing("finished", 5), standing("finished", 5)), number=5),
             "report", "racing", [None, None])
        .script,
        raced("input stops for just under 2 seconds")
        .get(input(0, first_tick=6, n=2), "ok", "racing", [None, None])
        .wait(4_499, "racing", [None, None])
        .get(input(1, first_tick=6, n=2, need_tick=12), "ok", "racing", [None, None], at=4_499)
        .wait(4_550, "racing", [None, None])
        .script,
        raced("input stops for 2 seconds")
        .get(input(0, first_tick=6, n=2), "ok", "racing", [None, None])
        .get(say_closed(1, received=2), "ok", "racing", [None, None], at=4_499)
        .wait(4_500, "reporting", ["dropped", "dropped"])
        .script,
        racing("input before the start, and too much of it")
        .get(input(0), "ok", "racing", [None, None], at=1_450)
        .get(input(1, first_tick=3, n=1), "ok", "racing", [None, None])
        .get(input(1, first_tick=1), "unaligned", "racing", [None, None])
        .get(packet("input", 1, {"first_tick": 0, "samples": [pad()] * 41}, received=2),
             "too-far-ahead", "racing", [None, None])
        .script,
        loading("input has no place before the start")
        .get(ready(0), "ok", "loading", [None, "race"])
        .get(input(0, received=1), "phase", "loading", [None, "race"])
        .script,
        raced("the hashes differ on the way")
        .get(packet("state-hash", 0, {"ticks": 60, "hash": wide(1)}, received=2, need_tick=6),
             "too-far-ahead", "racing", [None, None])
        .get(packet("state-hash", 0, {"ticks": 0, "hash": wide(1)}, received=2, need_tick=6),
             "ok", "racing", [None, None])
        .get(packet("state-hash", 1, {"ticks": 0, "hash": wide(2)}, received=2, need_tick=6),
             "ok", "racing", [None, None])
        .get(report(0, both), "ok", "reporting", [None, None])
        .get(report(1, both), "ok", closed("disputed"), ["closed", "closed"])
        .script,
    ]


def sessions():
    return {"sessions": player_scripts() + relay_scripts()}


# -----------------------------------------------------------------------------


def text(value):
    def plain(v):
        return v.hex() if isinstance(v, bytes) else v

    def walk(v):
        if isinstance(v, dict):
            return {k: walk(x) for k, x in v.items()}
        if isinstance(v, (list, tuple)):
            return [walk(x) for x in v]
        return plain(v)

    # One line for each entry of a file's lists.
    parts = []
    for key, v in walk(value).items():
        if isinstance(v, list):
            lines = ",\n".join("  " + json.dumps(x) for x in v)
            parts.append(f'"{key}": [\n{lines}\n]')
        else:
            parts.append(f'"{key}": {json.dumps(v)}')
    return "{\n" + ",\n".join(parts) + "\n}\n"


def main():
    check = sys.argv[1:] == ["--check"]
    if sys.argv[1:] and not check:
        sys.exit(__doc__)
    made = {"packets": packets, "input": inputs, "hashes": hashes, "lobby": lobby,
            "sessions": sessions}
    stale = []
    for name, make in made.items():
        path = OUT / f"{name}.json"
        new = text({"version": VERSION} | make())
        if not check:
            path.write_text(new)
        elif not path.exists() or path.read_text() != new:
            stale.append(path.name)
    if stale:
        sys.exit("not what fixtures.py writes: " + ", ".join(stale))


if __name__ == "__main__":
    main()
