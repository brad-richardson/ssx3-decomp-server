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
NONE = 2**32 - 1

KINDS = {
    "hello": 0x01, "refuse": 0x02, "player-data": 0x03, "race": 0x04, "ready": 0x05,
    "start": 0x06, "input": 0x10, "peer-input": 0x11, "frames": 0x12, "state-hash": 0x13,
    "keep-alive": 0x14, "quit": 0x20, "dropped": 0x21, "result": 0x22, "closed": 0x23,
}
CONTROL = {k for k, v in KINDS.items() if v < 0x10 or v >= 0x20}
MISMATCHES = ["simulation", "content", "settings", "pick", "event", "player-data", "opening",
              "assignment"]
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
    lead = NONE if m["lead"] is None else m["lead"]
    out = struct.pack("<IIB", m["first_tick"], lead, len(m["frames"]))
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
        # Player 1 lets go of everything, is filled in twice and is then out.
        ("frames", packet("frames", RELAY, {"first_tick": 600, "lead": 1500, "frames": [
            {"samples": both, "filled": []},
            {"samples": both, "filled": [1]},
            {"samples": {"0": pad((0, 254)), "1": pad()}, "filled": [1]},
            {"samples": {"0": pad()}, "filled": []},
            {"samples": {"0": pad()}, "filled": [0]},
        ]}, received=2, **middle)),
        ("frames-without-a-lead", packet("frames", RELAY, {
            "first_tick": 0, "lead": None, "frames": [{"samples": both, "filled": [0]}]})),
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
            "first_tick": LAST, "lead": NONE - 1, "frames": [{"samples": both, "filled": []}] * 64})),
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
    # What no race of two has, but what any reader has to take.
    codec_only = {
        "race-of-a-test", "need-tick-at-its-limit", "input-at-its-limit", "frames-at-their-limit",
        "frames-without-a-lead", "peer-input-of-slot-5", "dropped-at-its-limit", "result",
        "result-at-its-limit", "as-large-as-a-packet-can-be",
    }
    assert codec_only < set(by_name)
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
        ("mismatch-9", changed("refuse", 42, b"\x09"), "value"),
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
        "play-with-a-preset-nobody-defined": {"humans": [
            described()["humans"][0],
            {"persona": wide(2), "character": 7, "loadout": {"preset": 1}}]},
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
        "packets": [{"name": n, "hex": by_name[n], "packet": p, "codec_only": n in codec_only}
                    for n, p in valid],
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
    steps = [{"why": why, "first_tick": t, "samples": s, "result": r, "next": n}
             for why, t, s, r, n in steps]
    # Samples nobody needs any more, and a frame closed without one.
    settled = [
        {"why": "a new track", "first_tick": 0, "samples": [a, b, c, c], "result": "new",
         "next": 12},
        {"why": "everyone has the first 6 ticks", "forget": 6, "next": 12},
        {"why": "settled ticks aren't compared, the ones after them are new", "first_tick": 0,
         "samples": [b, c, c, c, a], "result": "new", "next": 15},
        {"why": "a kept tick still is", "first_tick": 3, "samples": [b, b], "result": "conflict",
         "next": 15},
        {"why": "the frames up to 21 were closed without it", "skip": 21, "next": 21},
        {"why": "a late release, with the next sample in time", "first_tick": 15,
         "samples": [c, c, a], "result": "new", "next": 24},
        {"why": "only late samples", "first_tick": 15, "samples": [a], "result": "nothing",
         "next": 24},
        {"why": "two in time", "first_tick": 21, "samples": [a, b], "result": "new", "next": 27},
        {"why": "the frame for 21 was closed with the sample", "skip": 24, "next": 27},
        {"why": "so that one is settled too", "first_tick": 21, "samples": [c, b, c],
         "result": "new", "next": 30},
    ]
    return {"ticks_per_sample": 3, "limit": 30, "steps": steps, "settled": settled}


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
    # Minus zero equals zero as a number, and not here.
    zero = [[{"random": [0] * 6, "riders": [
        rider | {"position": [x, 0.0, 0.0]}, rider]}] for x in (0.0, -0.0)]
    by_name = {p["name"]: p["packet"]["message"] for p in packets()["packets"]}
    other = b"0123456789abcdeg"
    bodies = [(RACE, "race"), (other, "race"), (RACE, "race-ranked"), (RACE, "race-of-a-test")]
    return {
        "fnv1a": [{"text": t, "hash": wide(fnv(t.encode()))} for t in ("", "a", "foobar")],
        "races": [{"race": i.hex(), "packet": n, "digest": digest(by_name[n], i)}
                  for i, n in bodies],
        "block": {"rule": "byte i is i mod 251", "bytes": BLOCK_BYTES, "hash": wide(fnv(BLOCK))},
        "states": [s | h for s, h in zip(states, chain(states))],
        "zeros": [s | h for z in zero for s, h in zip(z, chain(z))],
    }


# ---- lobby.json -------------------------------------------------------------


def lobby():
    both = "forwarded,framed"
    one = {"versions": [1], "deliveries": ["forwarded", "framed"]}
    simple = {"versions": [1], "deliveries": ["forwarded"]}
    framed = {"versions": [1], "deliveries": ["framed"]}
    two = {"versions": [2], "deliveries": ["forwarded"]}
    newest = {"versions": [2, 1], "deliveries": ["forwarded"]}

    def fields(v, c):
        return {"S3NP": v, "S3CAP": c}

    offers = [
        ("a stock server", None, None, False, one, "stock"),
        ("one that was not stock before", None, None, True, one, "changed"),
        ("capabilities without a version", None, both, False, one, "stock"),
        ("this version", "1", both, False, one, "1:forwarded,framed"),
        ("this version among others", "1,2", "framed", True, one, "1:framed"),
        ("a word nobody knows", "1", "teleport,forwarded", False, one, "1:forwarded"),
        ("only unknown words", "1", "teleport", False, one, "server-too-old"),
        ("a delivery this game doesn't have", "1", "framed", False, simple, "server-too-old"),
        ("a game with one delivery", "1", both, False, simple, "1:forwarded"),
        ("a word with a digit and a dash", "1", "frames-2,forwarded", False, one, "1:forwarded"),
        ("the best version of several", "1,2,3", both, False, newest, "2:forwarded"),
        ("a newer server", "2,3", both, False, one, "game-too-old"),
        ("an older server", "1", both, False, two, "server-too-old"),
        ("an older and a newer version", "1,3", both, False, two, "game-too-old"),
        ("a version between this game's", "2", both, False, one | {"versions": [3, 1]},
         "server-too-old"),
        ("11 is not 1", "11", both, False, one, "game-too-old"),
    ]
    # One grammar for all of the messages.
    malformed = [
        ("not a number", "1,x", both), ("an empty field", "", both), ("an empty part", "1,", both),
        ("version 0", "0,1", both), ("a sign", "+1", both), ("a space", "1, 2", both),
        ("a leading zero", "01", both), ("version 65536", "65536", both),
        ("a version twice", "1,1", both), ("no capabilities", "1", None),
        ("empty capabilities", "1", ""), ("a word twice", "1", "framed,framed"),
        ("a capital letter", "1", "Framed"), ("also beside a good word", "1", "framed,Framed"),
    ]
    offers += [(why, v, c, False, one, "unreadable") for why, v, c in malformed]
    answers = [
        ("a stock game", None, None, one, "stock"),
        ("what was offered", "1", both, one, "1:forwarded,framed"),
        ("less than was offered", "1", "framed", one, "1:framed"),
        ("a word this server doesn't have", "1", both, simple, "1:forwarded"),
        ("two versions", "1,2", both, one, "malformed"),
        ("a version that wasn't offered", "2", both, one, "version"),
        ("no common delivery", "1", "framed", simple, "capability"),
        ("only unknown words", "1", "teleport", one, "capability"),
        ("no version", None, both, one, "malformed"),
    ] + [(why, v, c, one, "malformed") for why, v, c in malformed]
    pairs = [
        ("both can do both", one, one, "1:forwarded"),
        ("one can only forward", simple, one, "1:forwarded"),
        ("one can only do frames", one, framed, "1:framed"),
        ("nothing in common", simple, framed, "none"),
        ("another version", simple, two, "none"),
    ]
    selections = [
        ("the one both have", "1", "forwarded", simple, "forwarded"),
        ("one of two", "1", "framed", one, "framed"),
        ("a delivery this game didn't say", "1", "framed", simple, "unreadable"),
        ("a version this game didn't say", "2", "forwarded", simple, "unreadable"),
        ("more than one", "1", both, one, "unreadable"),
        ("none", None, None, one, "unreadable"),
    ]
    return {
        "offers": [{"why": w, **fields(v, c), "known": k, "build": b, "result": r}
                   for w, v, c, k, b, r in offers],
        "answers": [{"why": w, **fields(v, c), "build": b, "result": r}
                    for w, v, c, b, r in answers],
        "pairs": [{"why": w, "a": a, "b": b, "result": r} for w, a, b, r in pairs],
        "selections": [{"why": w, **fields(v, c), "build": b, "result": r}
                       for w, v, c, b, r in selections],
    }


# ---- times.json -------------------------------------------------------------


def starts():
    """When tick 0 is on a player's clock, from the start it got at `now`."""
    cases = [
        # why, now, sent, at, the echo's sent and held
        ("there and back in 40 ms", 900_000, 5_000_000, 6_000_000, (800_000, 60_000)),
        ("an odd round trip is halved down", 900_001, 5_000_000, 6_000_000, (800_000, 60_000)),
        ("no echo: no time on the way", 900_000, 5_000_000, 6_000_000, None),
        ("held for longer than it was away", 900_000, 5_000_000, 6_000_000, (800_000, 100_001)),
        ("held for exactly as long", 900_000, 5_000_000, 6_000_000, (800_000, 100_000)),
        ("the start has passed", 900_000, 5_000_000, 4_700_000, (800_000, 60_000)),
        ("it is this moment", 900_000, 5_000_000, 5_000_000, (900_000, 0)),
        ("the relay's clock wraps in between", 900_000, 2**32 - 400_000, 600_000,
         (800_000, 60_000)),
        ("it wraps after a start that has passed", 900_000, 100_000, 2**32 - 100_000, None),
        ("the player's clock has wrapped", 2**32 + 50_000, 5_000_000, 6_000_000,
         (2**32 - 10_000, 20_000)),
    ]
    out = []
    for why, now, sent, at, echo in cases:
        left = (at - sent + 2**31) % 2**32 - 2**31
        away = (now - echo[0]) % 2**32 - echo[1] if echo else 0
        out.append({
            "why": why, "now": now, "sent": sent, "at": at,
            "echo": echo and {"sent": echo[0], "held": echo[1]},
            "start": now + left - max(away, 0) // 2,
        })
    return out


def close(case):
    """The frames a relay closes, from the samples as they come in. `lead` is
    the one each player is told with its newest frame."""
    rate, stride = case["tick_rate"], case["ticks_per_sample"]
    neutral = [0] * case["channels"]
    limit = -(-2 * rate // stride)
    have = [{}, {}]
    fills, gone = [0, 0], {}
    frames, leads, dropped = [], [[], []], []
    events = sorted(case["events"], key=lambda e: e["at"])

    def deadline(n):
        return -(-n * stride * 1_000_000 // rate)

    def close_one():
        n = len(frames)
        samples, filled = {}, []
        for slot in range(2):
            if slot in gone:
                continue
            got = have[slot].get(n)
            if got is None:
                filled.append(slot)
                fills[slot] += 1
            else:
                fills[slot] = 0
            before = frames[-1]["samples"][str(slot)] if frames else neutral
            samples[str(slot)] = before if got is None else got[1]
            leads[slot].append(None if got is None else deadline(n) - got[0])
        frames.append({"samples": samples, "filled": filled})
        for slot in filled:
            if fills[slot] == limit:
                out(slot, "silent")

    def out(slot, reason):
        gone[slot] = reason
        dropped.append({"slot": slot, "tick": len(frames) * stride, "reason": reason})

    def all_there():
        left = [s for s in range(2) if s not in gone]
        return left and all(len(frames) in have[s] for s in left)

    def close_until(now, inclusive):
        while len(gone) < 2 and (
            all_there() or deadline(len(frames)) < now + inclusive
        ):
            close_one()

    for e in events:
        # What comes at the very moment a frame has to close is in time.
        close_until(e["at"], 0)
        if e["slot"] in gone:
            continue
        if "quit" in e:
            out(e["slot"], "quit")
            continue
        for i, sample in enumerate(e.get("samples", [])):
            n = e["first_tick"] // stride + i
            # What is closed already stays as it is.
            if n >= len(frames):
                have[e["slot"]].setdefault(n, (e["at"], sample))
    close_until(case["until"], 1)
    return case | {"frames": frames, "leads": leads, "dropped": dropped}


def closings():
    a, b, c, off = [9, 0], [0, 5], [1, 1], [0, 0]

    def case(why, until, *events, rate=120, stride=3):
        # Player 0 is always there in time, unless an event says otherwise.
        n = until * rate // (stride * 1_000_000) + 1
        steady = {"at": -50_000, "slot": 0, "first_tick": 0, "samples": [a] * n}
        return close({"why": why, "tick_rate": rate, "ticks_per_sample": stride, "channels": 2,
                      "until": until, "events": [steady, *events]})

    def sent(at, first_tick, *samples):
        return {"at": at, "slot": 1, "first_tick": first_tick, "samples": list(samples)}

    two_s = 80 * 25_000
    return [
        case("both early: closed before their time", 60_000, sent(-40_000, 0, b, b, c)),
        case("in time to the microsecond", 30_000, sent(-1, 0, b), sent(25_000, 3, c)),
        case("a microsecond late", 60_000, sent(0, 0, b), sent(25_001, 3, c, c)),
        case("a late release, with the next sample in time", 80_000, sent(-1, 0, b),
             sent(60_000, 3, off, off, off, c)),
        case("2 seconds without any input", two_s + 100_000),
        case("input again just before 2 seconds", two_s + 60_000,
             sent(79 * 25_000, 237, b, b, b, b)),
        case("input again just after that", two_s + 60_000, sent(79 * 25_000 + 1, 237, b, b, b, b)),
        case("2 seconds after some input", two_s + 200_000, sent(-1, 0, b, b)),
        case("a player quits", 110_000, sent(-1, 0, b, b, b), {"at": 30_000, "slot": 1,
                                                                "quit": True}),
        case("2 seconds that are no whole number of samples", 2_400_000, sent(0, 0, b), rate=50,
             stride=8),
        case("a rate with no whole number of microseconds", 50_000, sent(16_667, 1, b), rate=60,
             stride=1),
    ]


def times():
    return {"starts": starts(), "closings": closings()}


# ---- sessions.json ----------------------------------------------------------


class Script:
    """One end of a race, played step by step. Steps are at least 100 ms
    apart, so a control message that is not acknowledged is due again at
    every step."""

    def __init__(self, name, end, **setup):
        self.script = {"name": name, "end": end} | setup | {"steps": []}
        self.at = 0
        # By the other side's sender number: the time of its latest packet
        # that was fine, and the number of its last control message.
        self.heard, self.received = {}, {}

    def step(self, action, value, result, phase, sending, at=None):
        self.at = self.at + 100 if at is None else at
        self.script["steps"].append({
            "at": self.at, action: value, "result": result, "phase": phase, "sending": sending})
        return self

    def get(self, p, result, phase, sending, at=None):
        at = self.at + 100 if at is None else at
        p = {**p, "sent": at * 1000}
        step = {"hex": encode(p), "kind": p["kind"]}
        if self.script["end"] == "relay":
            step["from"] = p["sender"]
        if result == "ok":
            # The clocks of both sides are the same here.
            self.heard[p["sender"]] = at
            last = self.received.get(p["sender"], 0)
            self.received[p["sender"]] = max(last, p["number"])
        return self.step("receive", step, result, phase, sending, at)

    def do(self, action, phase, sending, at=None, result="ok", **values):
        return self.step("do", {"action": action} | values, result, phase, sending, at)

    def wait(self, at, phase, sending):
        return self.do("nothing", phase, sending, at)

    def sends(self, *packets):
        """Everything the end sends at this step, to the byte. Each is the
        kind, the message, the number and the needed tick; for the relay with
        the slot it goes to before that."""
        out = []
        for p in packets:
            to = p[0] if self.script["end"] == "relay" else None
            kind, message, number, need = p[-4:]
            other = RELAY if to is None else to
            heard = self.heard.get(other)
            echo = heard and {"sent": heard * 1000, "held": (self.at - heard) * 1000}
            sender = RELAY if to is not None else self.script["place"]["slot"]
            made = encode(packet(kind, sender, message, number=number, need_tick=need,
                                 received=self.received.get(other, 0), sent=self.at * 1000,
                                 echo=echo or None))
            out.append({"hex": made, "kind": kind} | ({} if to is None else {"to": to}))
        self.script["steps"][-1]["out"] = out
        return self


def ready(sender, number=2, received=1, opening=7, m=None):
    return packet("ready", sender, {"race": digest(m or described()), "opening": wide(opening)},
                  number=number, received=received)


def ended(ticks, *standings, h=99):
    return {"ticks": ticks, "hash": wide(h), "standings": list(standings)}


ROSTER = [3, 7]
HELD, LEFT = pad((0, 255)), pad((9, 127))


def player_scripts():
    r = packet("race", RELAY, described(), received=1)
    start = packet("start", RELAY, {"at": 2_400_000}, number=2, received=2)
    quit_0 = {"slot": 1, "tick": 0, "reason": "quit"}
    place = {"slot": 0, "persona": wide(0xA11CE), "profile": "play", "ranked": False,
             "delivery": "forwarded"}

    def player(name, character=3, place=place, **changes):
        s = Script(name, "player", race=RACE.hex(), place=place,
                   hello=hello(character, **changes))
        return s.wait(100, "joining", "hello")

    def racing(name, r=r, place=place):
        s = player(name, place=place).get(r, "ok", "loading", None)
        s.do("loaded", "ready", "ready", characters=ROSTER, opening=wide(7))
        return s.get(start, "ok", "racing", None)

    def peer(first_tick, *samples, slot=1, need=0, received=2):
        return packet("peer-input", RELAY, {"slot": slot, "first_tick": first_tick,
                                            "samples": list(samples)},
                      need_tick=need, received=received)

    def alive(received, need=0):
        return packet("keep-alive", RELAY, received=received, need_tick=need)

    def dropped(tick, slot=1, reason="silent", need=0):
        return packet("dropped", RELAY, {"slot": slot, "tick": tick, "reason": reason},
                      number=3, received=2, need_tick=need)

    def ran(*inputs):
        return [{str(slot): v for slot, v in enumerate(i) if v is not None} for i in inputs]

    def own(first_tick, *samples):
        return {"first_tick": first_tick, "samples": list(samples)}

    off = pad()
    made = [off, off, HELD, LEFT]
    end = ended(12, standing("finished", 9, 100), standing("did-not-finish", 0, 50))
    agreed = packet("closed", RELAY, {"verdict": "agreed"}, number=3, received=3, need_tick=12)
    whole = (
        player("a race from the first packet to the last")
        .sends(("hello", hello(3), 1, 0))
        .get(packet("keep-alive", RELAY), "ok", "joining", "hello")
        .get(r, "ok", "loading", None)
        .sends(("keep-alive", {}, 0, 0))
        .get(r, "ok", "loading", None)
        .do("loaded", "loading", None, result="conflict", characters=[3, 8], opening=wide(7))
        .do("loaded", "ready", "ready", characters=ROSTER, opening=wide(7))
        .sends(("ready", {"race": digest(described()), "opening": wide(7)}, 2, 0))
        .get(r, "ok", "ready", "ready")
        # Sent at 800 ms, for 1,000 ms later.
        .get(packet("start", RELAY, {"at": 1_800_000}, number=2, received=2,
                    echo={"sent": 600_000, "held": 160_001}), "ok", "racing", None)
        .sends(("keep-alive", {}, 0, 0))
        .do("start", "racing", None, start=1_780_001)
        .do("push", "racing", None, samples=made)
        .sends(("input", own(0, *made), 0, 0))
        .get(peer(0, off, LEFT, need=6), "ok", "racing", None)
        .sends(("input", own(6, HELD, LEFT), 0, 6))
        .do("run", "racing", None, at=1_800, inputs=ran(*[[off, off]] * 3, *[[off, LEFT]] * 3))
        # The first of these is there already.
        .get(peer(3, LEFT, LEFT, HELD, need=6), "ok", "racing", None)
        .do("run", "racing", None, inputs=ran(*[[HELD, LEFT]] * 3, *[[LEFT, HELD]] * 3))
        .sends(("input", own(6, HELD, LEFT), 0, 12))
        # The last samples aren't acknowledged yet, so they go on.
        .do("finish", "reporting", "result", report=end)
        .sends(("result", end, 3, 12), ("input", own(6, HELD, LEFT), 0, 12))
        .do("quit", "reporting", "result")
        .sends(("result", end, 3, 12), ("input", own(6, HELD, LEFT), 0, 12))
        .get(alive(3, need=9), "ok", "reporting", None)
        .sends(("input", own(9, LEFT), 0, 12))
        .get(alive(3, need=12), "ok", "reporting", None)
        .sends()
        .get(agreed, "ok", "closed:agreed", None)
        .sends(("keep-alive", {}, 0, 12))
        .get(agreed, "ok", "closed:agreed", None)
        .sends(("keep-alive", {}, 0, 12))
        .script
    )

    by_frames = described(delivery="framed")
    f_race = packet("race", RELAY, by_frames, received=1)
    f_place = place | {"delivery": "framed"}

    def framed(name):
        s = player(name, place=f_place).get(f_race, "ok", "loading", None)
        return s.do("loaded", "ready", "ready", characters=ROSTER, opening=wide(7))

    def frames(first_tick, *all_frames, lead=None, need=0, received=2):
        made = [{"samples": {str(i): v for i, v in enumerate(f[0]) if v is not None},
                 "filled": f[1]} for f in all_frames]
        return packet("frames", RELAY, {"first_tick": first_tick, "lead": lead, "frames": made},
                      need_tick=need, received=received)

    late = packet("start", RELAY, {"at": 450_000}, number=2, received=2, need_tick=6)
    alone = ended(9, standing("finished", 8, 10), standing("dropped", 0, 5))
    unconfirmed = packet("closed", RELAY, {"verdict": "unconfirmed"}, number=4, received=3,
                         need_tick=9)

    def framed_racing(name):
        """Two frames were closed before the start came, both without player
        0's samples; it sends from the next one on."""
        return (
            framed(name)
            .get(frames(0, ([off, off], [0]), ([off, HELD], [0]), need=6), "ok", "ready", None)
            .get(late, "ok", "racing", None)
            .sends(("keep-alive", {}, 0, 6))
            .do("sampled", "racing", None, tick=6)
            .do("push", "racing", None, samples=[LEFT])
            .sends(("input", own(6, LEFT), 0, 6))
        )

    return [
        whole,
        framed_racing("frames that a departure overtakes")
        .get(frames(3, ([off, HELD], [0]), ([LEFT, None], []), lead=1500, need=9), "ok",
             "racing", None)
        .do("lead", "racing", None, lead=None)
        .do("run", "racing", None, inputs=ran(*[[off, off]] * 3, *[[off, HELD]] * 3))
        .get(dropped(6, need=9), "ok", "racing", None)
        .sends(("keep-alive", {}, 0, 6))
        .get(frames(6, ([LEFT, None], []), lead=1500, need=9, received=2), "ok", "racing", None)
        .do("lead", "racing", None, lead=1500)
        .do("run", "racing", None, inputs=ran(*[[LEFT, None]] * 3))
        .do("finish", "reporting", "result", report=alone)
        .sends(("result", alone, 3, 9))
        .get(unconfirmed, "ok", "closed:unconfirmed", None)
        .script,
        framed_racing("the lead of a frame that has to wait")
        .get(frames(6, ([LEFT, HELD], []), ([LEFT, None], []), lead=1500, need=12), "ok",
             "racing", None)
        .do("lead", "racing", None, lead=None)
        .get(dropped(9, need=12), "ok", "racing", None)
        .get(frames(9, ([LEFT, None], []), lead=700, need=12), "ok", "racing", None)
        .do("lead", "racing", None, lead=700)
        .script,
        framed_racing("frames after the departure")
        .get(dropped(6, need=9), "ok", "racing", None)
        .get(frames(3, ([off, HELD], [0]), ([LEFT, None], []), lead=1500, need=9), "ok",
             "racing", None)
        .do("run", "racing", None,
            inputs=ran(*[[off, off]] * 3, *[[off, HELD]] * 3, *[[LEFT, None]] * 3))
        .script,
        framed_racing("frames that no relay makes")
        .get(frames(6, ([LEFT, LEFT], [1]), need=9), "conflict", "racing", None)
        .get(frames(6, ([HELD, HELD], []), ([HELD, off], [1]), need=9), "conflict", "racing",
             None)
        .get(frames(0, ([off, off], [0]), ([off, off], []), need=9), "conflict", "racing", None)
        .get(dropped(3, need=9), "conflict", "racing", None)
        .get(dropped(7, need=9), "unaligned", "racing", None)
        .get(dropped(6, need=9), "ok", "racing", None)
        .get(frames(6, ([LEFT, HELD], []), need=9), "conflict", "racing", None)
        .get(peer(0, off, need=9), "phase", "racing", None)
        .script,
        framed_racing("frames from before, after a gap and without a slot")
        .get(frames(6, ([LEFT, HELD], []), need=9), "ok", "racing", None)
        .get(frames(0, ([off, off], [0]), ([off, HELD], [0]), ([LEFT, HELD], []), need=9), "ok",
             "racing", None)
        .get(frames(12, ([HELD, HELD], [0]), need=9), "ok", "racing", None)
        # Two without slot 1, and nobody said yet that it is out.
        .get(frames(9, ([LEFT, None], []), ([LEFT, None], []), need=15), "ok", "racing", None)
        .do("run", "racing", None,
            inputs=ran(*[[off, off]] * 3, *[[off, HELD]] * 3, *[[LEFT, HELD]] * 3))
        # What was run isn't kept, so it isn't compared.
        .get(frames(0, ([HELD, off], [0]), need=15), "ok", "racing", None)
        .script,
        framed("a first frame filled with something")
        .get(frames(0, ([HELD, off], [0]), need=3), "conflict", "ready", "ready")
        .get(frames(0, ([off, off], [0, 1]), need=3), "ok", "ready", None)
        .script,
        framed("how far a framed relay can be ahead")
        .get(frames(0, ([off, off], [0, 1]), need=484), "acknowledgement", "ready", "ready")
        .get(frames(0, ([off, off], [0, 1]), need=483), "acknowledgement", "ready", "ready")
        .get(frames(0, ([off, off], [0, 1]), need=480), "ok", "ready", None)
        # A departure counts all the same: it was too far behind.
        .get(packet("start", RELAY, {"at": 0}, number=2, received=2, need_tick=600), "ok",
             "racing", None)
        .get(dropped(600, slot=0, need=600), "ok", "closed:out:silent", None)
        .script,
        player("another build is refused by the player itself", simulation="b2" * 32)
        .get(r, "ok", "leaving", "refuse")
        .sends(("refuse", {"why": "simulation"}, 2, 0))
        .get(packet("closed", RELAY, {"verdict": "refused", "why": "simulation"},
                    number=2, received=2), "ok", "closed:refused", None)
        .script,
        player("a pick that was changed on the way is refused", character=4)
        .get(r, "ok", "leaving", "refuse")
        .sends(("refuse", {"why": "pick"}, 2, 0))
        .script,
        *(player(f"the lobby said another {what}", place=place | other)
          .get(r, "ok", "leaving", "refuse")
          .sends(("refuse", {"why": "assignment"}, 2, 0))
          .script
          for what, other in {
              "persona": {"persona": wide(0xA11CF)}, "profile": {"profile": "test"},
              "ranking": {"ranked": True}, "delivery": {"delivery": "framed"}}.items()),
        player("the game does not have the course")
        .get(r, "ok", "loading", None)
        .do("refuse", "leaving", "refuse", why="event")
        .script,
        player("messages out of place change nothing")
        .get(packet("start", RELAY, {"at": 0}, received=1), "phase", "joining", "hello")
        # Its number is still free.
        .get(r, "ok", "loading", None)
        .script,
        player("what the relay acknowledges has to have been sent")
        .get(packet("race", RELAY, described(), received=2), "acknowledgement", "joining",
             "hello")
        .get(packet("race", RELAY, described(), received=1, need_tick=3), "acknowledgement",
             "joining", "hello")
        .get(r, "ok", "loading", None)
        .script,
        racing("so does the input, and only that")
        .do("push", "racing", None, samples=[off] * 80)
        .sends(("input", own(0, *[off] * 64), 0, 0))
        .get(alive(2, need=195), "acknowledgement", "racing", None)
        .get(alive(2, need=1), "acknowledgement", "racing", None)
        .get(alive(2, need=192), "ok", "racing", None)
        .sends(("input", own(192, *[off] * 16), 0, 0))
        .get(alive(2, need=240), "ok", "racing", None)
        .sends()
        # One that was overtaken.
        .get(alive(2, need=192), "ok", "racing", None)
        .sends()
        .script,
        racing("an old message with a new acknowledgement")
        .do("push", "racing", None, samples=[off, off])
        .sends(("input", own(0, off, off), 0, 0))
        .get(start | {"need_tick": 6}, "ok", "racing", None)
        .sends(("keep-alive", {}, 0, 0))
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
        .get(dropped(0, slot=0), "ok", "closed:out:silent", None)
        .sends(("keep-alive", {}, 0, 0))
        .script,
        racing("input of a player that is out")
        .get(peer(0, off, off), "ok", "racing", None)
        .get(dropped(3), "conflict", "racing", None)
        .get(dropped(9), "ok", "racing", None)
        .get(peer(6, off, off), "conflict", "racing", None)
        .get(peer(6, off), "ok", "racing", None)
        # Nobody goes twice, and who isn't in the race can't go.
        .get(dropped(9) | {"number": 4}, "conflict", "racing", None)
        .get(dropped(9, slot=2) | {"number": 4}, "conflict", "racing", None)
        .script,
        player("a departure before there is a race", place=place | {"slot": 1})
        .do("quit", "leaving", "hello")
        .get(dropped(0, slot=0) | {"number": 1, "received": 0}, "conflict", "leaving", "hello")
        .script,
        racing("the player leaves, and the first answer is lost")
        .do("quit", "leaving", "quit")
        .wait(700, "leaving", "quit")
        .get(packet("dropped", RELAY, quit_0 | {"slot": 0}, number=3, received=3), "ok",
             "closed:out:quit", None)
        .script,
        racing("a report the race can't have")
        .do("finish", "racing", None, result="report",
            report=ended(0, standing("riding"), standing("riding")))
        .do("finish", "racing", None, result="report",
            report=ended(0, standing("finished", 1), standing("finished", 1), h=7))
        .do("finish", "racing", None, result="report",
            report=ended(3, standing("finished", 1), standing("finished", 1)))
        .get(packet("dropped", RELAY, quit_0, number=3, received=2), "ok", "racing", None)
        # Nothing ran, so the race is still the loaded one.
        .do("finish", "racing", None, result="report",
            report=ended(0, standing("riding"), standing("quit")))
        .do("finish", "reporting", "result",
            report=ended(0, standing("riding"), standing("quit"), h=7))
        .script,
        player("nothing is heard for 10 seconds")
        .wait(9_900, "joining", "hello")
        .get(packet("start", RELAY, {"at": 0}, received=1), "phase", "joining", None,
             at=9_999)
        .wait(10_000, "closed:link-lost", None)
        .script,
        player("the relay is there and doesn't acknowledge")
        .get(alive(0), "ok", "joining", "hello", at=5_000)
        .get(alive(0), "ok", "joining", "hello", at=9_999)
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

    def input(slot, received=2, first_tick=0, n=2, samples=None, **fields):
        return packet("input", slot, {"first_tick": first_tick,
                                      "samples": samples or neutral[:n]},
                      received=received, **fields)

    def raced(name):
        """Six ticks of both players' input; tick 0 is at 2,400 ms."""
        return (racing(name).get(input(0), "ok", "racing", [None, None], at=2_400)
                .get(input(1, need_tick=6), "ok", "racing", [None, None]))

    def report(slot, m, number=3, received=2):
        return packet("result", slot, m, number=number, received=received, need_tick=6)

    def closed(verdict):
        return f"closed:{verdict}"

    def state(slot, ticks, h, need=60):
        return packet("state-hash", slot, {"ticks": ticks, "hash": wide(h)}, received=2,
                      need_tick=need)

    def sixty(name):
        """As raced(), for 60 ticks."""
        off = [pad()] * 20
        return (racing(name)
                .get(input(0, samples=off), "ok", "racing", [None, None], at=2_400)
                .get(input(1, samples=off, need_tick=60), "ok", "racing", [None, None]))

    def report_60(slot, h=99):
        m = ended(60, standing("finished", 5, 100), standing("finished", 5, 200), h=h)
        return packet("result", slot, m, number=3, received=2, need_tick=60)

    def peer(slot, first_tick, *samples):
        return {"slot": slot, "first_tick": first_tick, "samples": list(samples)}

    def say_closed(slot, received=3):
        return packet("keep-alive", slot, received=received, need_tick=6)

    late = packet("quit", 0, number=4, received=2, need_tick=6)
    quit_1 = packet("quit", 1, number=3, received=2, need_tick=6)
    other = ended(6, standing("finished", 5, 100), standing("finished", 5, 201))
    alone = ended(6, standing("riding", 0, 100), standing("quit"))
    return [
        relay("a race from the first packet to the last")
        .get(h0, "ok", "joining", [None, None])
        .sends((0, "keep-alive", {}, 0, 0))
        .get(h1, "ok", "loading", ["race", "race"])
        .sends((0, "race", described(), 1, 0), (1, "race", described(), 1, 0))
        .get(ready(0), "ok", "loading", [None, "race"])
        .sends((0, "keep-alive", {}, 0, 0), (1, "race", described(), 1, 0))
        # Tick 0 is 2 seconds later.
        .get(ready(1), "ok", "racing", ["start", "start"])
        .sends((0, "start", {"at": 2_400_000}, 2, 0), (1, "start", {"at": 2_400_000}, 2, 0))
        .get(packet("keep-alive", 0, received=2), "ok", "racing", [None, "start"])
        .sends((1, "start", {"at": 2_400_000}, 2, 0))
        .get(input(1, samples=[LEFT, LEFT]), "ok", "racing", [None, None])
        .sends((0, "peer-input", peer(1, 0, LEFT, LEFT), 0, 0))
        .get(input(0, samples=[HELD, pad()], need_tick=3), "ok", "racing", [None, None])
        .sends((0, "peer-input", peer(1, 3, LEFT), 0, 6),
               (1, "peer-input", peer(0, 0, HELD, pad()), 0, 6))
        .get(report(0, both), "ok", "reporting", [None, None], at=2_500)
        .get(report(1, both), "ok", closed("agreed"), ["closed", "closed"])
        .sends(*((slot, "closed", {"verdict": "agreed"}, 3, 6) for slot in (0, 1)))
        .script,
        raced("a sample changes after everyone has it")
        # Player 0 has none of player 1's input yet, and player 1 has all of the other's.
        .get(input(1, samples=[HELD, HELD], need_tick=6), "conflict", "racing", [None, None])
        .get(input(0, samples=[HELD, HELD, LEFT]), "ok", "racing", [None, None])
        .sends((0, "peer-input", peer(1, 0, pad(), pad()), 0, 9),
               (1, "peer-input", peer(0, 6, LEFT), 0, 6))
        .script,
        raced("a player reports, and its last input comes after that")
        .get(input(1, first_tick=6, n=1, need_tick=6), "ok", "racing", [None, None])
        .get(packet("result", 0, ended(9, *both["standings"]), number=3, received=2,
                    need_tick=9), "ok", "reporting", [None, None])
        .get(packet("result", 1, ended(9, *both["standings"]), number=3, received=2,
                    need_tick=6), "report", "reporting", [None, None])
        .get(input(0, first_tick=6, n=1, need_tick=9), "ok", "reporting", [None, None])
        .sends((1, "peer-input", peer(0, 6, pad()), 0, 9))
        .get(packet("result", 1, ended(9, *both["standings"]), number=3, received=2,
                    need_tick=9), "ok", closed("agreed"), ["closed", "closed"])
        .script,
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
                    number=2), "address", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 0, "bytes": BLOCK[:PIECE].hex()},
                    number=2), "ok", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 1,
                                       "bytes": BLOCK[PIECE:2 * PIECE].hex()},
                    number=3), "ok", "joining", [None, None])
        .get(packet("player-data", 1, {"slot": 1, "piece": 2, "bytes": BLOCK[2 * PIECE:].hex()},
                    number=4), "ok", closed("refused"), ["closed", "closed"])
        .script,
        relay("a preset that nobody defined")
        .get(h0, "ok", "joining", [None, None])
        .get(packet("hello", 1, hello(7, {"preset": 1})), "ok", closed("refused"),
             ["closed", "closed"])
        .sends(*((slot, "closed", {"verdict": "refused", "why": "pick"}, 1, 0)
                 for slot in (0, 1)))
        .script,
        relay("data that the pick doesn't have")
        .get(h0, "ok", "joining", [None, None])
        .get(packet("player-data", 0, {"slot": 0, "piece": 0, "bytes": BLOCK[:PIECE].hex()},
                    number=2), "phase", "joining", [None, None])
        .script,
        loading("a player refuses")
        .get(packet("refuse", 1, {"why": "event"}, number=2, received=1), "ok",
             closed("refused"), ["race", "closed"])
        .script,
        loading("the loaded races differ")
        .get(ready(0), "ok", "loading", [None, "race"])
        .get(ready(1, opening=8), "ok", closed("refused"), ["closed", "closed"])
        .script,
        loading("ready for another race, and then for this one")
        .get(ready(0, m=described(course=6)), "conflict", "loading", ["race", "race"])
        .get(ready(0, m=described(course=6)), "conflict", "loading", ["race", "race"])
        .get(ready(0), "ok", "loading", [None, "race"])
        .get(ready(0, number=3), "phase", "loading", [None, "race"])
        .script,
        loading("ready before the race can have come")
        .get(ready(0, received=0), "acknowledgement", "loading", ["race", "race"])
        .get(ready(0), "ok", "loading", [None, "race"])
        .script,
        loading("a player leaves before the start")
        .get(packet("quit", 0, number=2, received=1), "ok", closed("left"), ["closed", "race"])
        .script,
        raced("a player leaves in the race")
        .get(quit_1, "ok", "reporting", ["dropped", "dropped"])
        # Who stays still needs the last input of who went.
        .sends((0, "dropped", {"slot": 1, "tick": 6, "reason": "quit"}, 3, 6),
               (0, "peer-input", peer(1, 0, pad(), pad()), 0, 6),
               (1, "dropped", {"slot": 1, "tick": 6, "reason": "quit"}, 3, 6))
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
        .get(report(0, ended(6, standing("finished", 5), standing("riding"))),
             "report", "racing", [None, None])
        .get(report(0, ended(9, standing("finished", 5), standing("finished", 5))),
             "report", "racing", [None, None])
        .script,
        racing("a race that ends before it begins")
        .get(report(0, ended(0, standing("finished", 5), standing("finished", 5), h=7)) | {
            "need_tick": 0}, "report", "racing", [None, None])
        .get(quit_1 | {"need_tick": 0}, "ok", "reporting", ["dropped", "dropped"])
        .get(report(0, ended(0, standing("riding"), standing("quit"), h=7), received=3) | {
            "need_tick": 0}, "ok", closed("unconfirmed"), ["closed", "dropped"])
        .script,
        racing("an end before the beginning that isn't as it was loaded")
        .get(quit_1 | {"need_tick": 0}, "ok", "reporting", ["dropped", "dropped"])
        .get(report(0, ended(0, standing("riding"), standing("quit"), h=8), received=3) | {
            "need_tick": 0}, "ok", closed("disputed"), ["closed", "dropped"])
        .script,
        raced("input stops for just under 2 seconds")
        .get(input(0, first_tick=6, n=2), "ok", "racing", [None, None])
        .wait(4_499, "racing", [None, None])
        .get(input(1, first_tick=6, n=2, need_tick=12), "ok", "racing", [None, None], at=4_499)
        .wait(4_550, "racing", [None, None])
        .script,
        raced("input comes again after exactly 2 seconds")
        .get(input(0, first_tick=6, n=2), "ok", "racing", [None, None])
        .get(input(1, first_tick=6, n=2, need_tick=12), "ok", "racing", [None, None], at=4_500)
        .script,
        racing("both stop for 2 seconds at once")
        .get(input(0), "ok", "racing", [None, None])
        .get(input(1), "ok", "racing", [None, None])
        # What came before tick 0 counts from tick 0 on.
        .wait(4_399, "racing", [None, None])
        .wait(4_400, closed("no-result"), ["dropped", "dropped"])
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
        sixty("the hashes differ on the way, and the reports don't")
        .get(state(0, 120, 1), "too-far-ahead", "racing", [None, None])
        .get(state(0, 59, 1), "too-far-ahead", "racing", [None, None])
        .get(state(0, 60, 99), "ok", "racing", [None, None])
        .get(state(1, 60, 98), "ok", "racing", [None, None])
        .get(report_60(0), "ok", "reporting", [None, None])
        .get(report_60(1), "ok", closed("disputed"), ["closed", "closed"])
        .script,
        sixty("the hashes are the same, and the reports have another for that tick")
        .get(state(0, 60, 98), "ok", "racing", [None, None])
        .get(state(1, 60, 98), "ok", "racing", [None, None])
        .get(report_60(0), "ok", "reporting", [None, None])
        .get(report_60(1), "ok", closed("disputed"), ["closed", "closed"])
        .script,
        sixty("a hash that comes after a report, but in time")
        .get(report_60(0), "ok", "reporting", [None, None])
        .get(state(1, 60, 98), "ok", "reporting", [None, None])
        .get(report_60(1), "ok", closed("disputed"), ["closed", "closed"])
        .script,
        sixty("a hash that comes after the verdict")
        .get(report_60(0), "ok", "reporting", [None, None])
        .get(report_60(1), "ok", closed("agreed"), ["closed", "closed"])
        .get(state(1, 60, 98), "ok", closed("agreed"), ["closed", "closed"])
        .script,
        sixty("a hash of the loaded race that isn't the one it was ready with")
        .get(state(0, 0, 8), "ok", "racing", [None, None])
        .get(report_60(0), "ok", "reporting", [None, None])
        .get(report_60(1), "ok", closed("disputed"), ["closed", "closed"])
        .script,
        sixty("what the relay acknowledges has been sent to this player")
        .get(say_closed(0) | {"received": 2, "need_tick": 63}, "acknowledgement", "racing",
             [None, None])
        .get(say_closed(0) | {"received": 2, "need_tick": 59}, "acknowledgement", "racing",
             [None, None])
        .get(say_closed(0) | {"received": 2, "need_tick": 60}, "ok", "racing", [None, None])
        .script,
        racing("what didn't fit in a packet isn't sent yet")
        .get(input(0), "ok", "racing", [None, None], at=2_400)
        .get(input(1, samples=[pad()] * 64), "ok", "racing", [None, None], at=3_000)
        .get(input(1, first_tick=192, samples=[pad()] * 16), "ok", "racing", [None, None],
             at=3_400)
        .sends((0, "peer-input", peer(1, 0, *[pad()] * 64), 0, 6),
               (1, "peer-input", peer(0, 0, pad(), pad()), 0, 240))
        .get(say_closed(0, received=2) | {"need_tick": 240}, "acknowledgement", "racing",
             [None, None])
        .get(say_closed(0, received=2) | {"need_tick": 192}, "ok", "racing", [None, None])
        .sends((0, "peer-input", peer(1, 192, *[pad()] * 16), 0, 6),
               (1, "peer-input", peer(0, 0, pad(), pad()), 0, 240))
        .get(say_closed(0, received=2) | {"need_tick": 240}, "ok", "racing", [None, None])
        .script,
        loading("an old packet with a new acknowledgement")
        .get(h0 | {"received": 1}, "ok", "loading", [None, "race"])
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


def manifest(texts):
    """What both ends of a draft have to have the same of."""
    files = {name: wide(fnv(text.encode())) for name, text in sorted(texts.items())}
    whole = "".join(f"{name} {h}\n" for name, h in files.items())
    return {"hash": "fnv1a64", "revision": wide(fnv(whole.encode())), "files": files}


def main():
    check = sys.argv[1:] == ["--check"]
    if sys.argv[1:] and not check:
        sys.exit(__doc__)
    made = {"packets": packets, "input": inputs, "hashes": hashes, "lobby": lobby,
            "times": times, "sessions": sessions}
    texts = {f"{name}.json": text({"version": VERSION} | make()) for name, make in made.items()}
    document = OUT.parent / "README.md"
    files = texts | {document.name: document.read_text()}
    texts["manifest.json"] = json.dumps({"version": VERSION} | manifest(files), indent=1) + "\n"
    stale = []
    for name, new in texts.items():
        path = OUT / name
        if not check:
            path.write_text(new)
        elif not path.exists() or path.read_text() != new:
            stale.append(name)
    if stale:
        sys.exit("not what fixtures.py writes: " + ", ".join(stale))


if __name__ == "__main__":
    main()
