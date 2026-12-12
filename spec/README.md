# SSX 3 race protocol (S3NP), version 1

**Draft.** It can still change until a tag says otherwise, and until then both ends have to be built from the same revision: the one that `revision` in `fixtures/manifest.json` names, which is a hash over this document and all fixtures. Nothing in this repository's server speaks it yet.

This is how two games and the relay between them run one online race. It is written so that another game or server could use it without looking at anyone's code.

**Sharing the format isn't enough to race each other.** Every game simulates the whole race by itself, so two games can only race if they compute the same thing from the same inputs, down to the last bit. The `simulation` field (section 5) stands for that, and section 12 lists what a game needs beyond this document.

| File | What it is |
|---|---|
| `fixtures/*.json` | Test vectors any implementation can check itself against (section 13) |
| `tools/fixtures.py` | Writes them from this document's layout, without using an implementation |

This document and the fixtures are [CC0](https://creativecommons.org/publicdomain/zero/1.0/): copy them freely. `tools/fixtures.py` is code and has this repository's MIT license.

"Must" and "may" are meant literally. `[SSX 3]` marks what only this game needs (section 12).

## 1. The model

- **Lockstep.** Every game runs the same ticks from the same inputs. Only inputs are sent, no positions.
- **A star.** Players only talk to the relay. Every packet goes over one link, between one player and the relay, and its acknowledgements and times are about that link.
- **The relay decides, but doesn't play.** It says what is raced, when it starts, whose input counts and who is out. It runs no game, so it can't tell who is right when two games disagree.
- **Pause is local.** A player's pause menu doesn't stop the race. While it is open the player sends released samples.

Two to six riders, of which two are players in a race people play. The format has room for more players; nothing has been tried with more than two.

## 2. Before the race: which server, which version

Settled in the lobby before two players are paired, so two versions never meet in a race. The same two fields go three ways:

| Field | Value |
|---|---|
| `S3NP` | Versions: decimal numbers from 1 to 65535 with commas between them, like `1` or `1,2` |
| `S3CAP` | Deliveries (section 7): words of `a` to `z`, `0` to `9` and `-`, with commas between them. Version 1 has `forwarded` and `framed`. They go for every version beside them. Unknown words are skipped |

There are no spaces, signs, leading zeros or empty parts, and nothing is listed twice. `S3NP` without `S3CAP`, a field that comes twice, and anything else that isn't like this is malformed.

1. **The offer.** The server's first reply (`@dir`) has both fields with everything it can do. A server of the original game has no `S3NP`.
2. **The answer.** The game picks the version it likes best among those, and logs in (`auth`) with both fields: that one version, and the deliveries both sides have, at least one. A game of the original has neither field.
3. **The selection.** The server only pairs players with the same version and a delivery both have. It never pairs a game without the fields with one that has them. With the race it names the one version and the one delivery. A game must not join a race for anything it didn't answer.

| What the game sees in the offer | What it does |
|---|---|
| No `S3NP`, server not known | A stock server. It never sends it anything of this protocol |
| No `S3NP` from a server that had it before, or that the player marked as one | Stop: "this server has changed". It must not fall back to stock |
| A version it speaks, and a delivery it has | Answer |
| None of its versions, but one newer than all of them | Stop: "update the game" |
| None of its versions and none newer, or no delivery it has | Stop: "this server is too old" |
| Malformed | Stop |

A server that can't take the answer says why in the field `S3NO` and closes the connection: `malformed` (also for more than one version), `version` (not one it offered) or `capability` (no common delivery). The reason can't come from the race link: a packet of another version isn't read past its version.

The lobby is plain TCP today. These fields are a hint, not proof of who the server is.

With the selection the lobby gives each player its **assignment**: the race's identifier, its slot, its persona, the profile, whether the race is ranked, and the delivery. It also gives the relay's address, and what the player needs to prove to the relay that a packet comes from it. Picks are made before the first packet of section 4; how players see each other's picks while they choose is the lobby's business.

## 3. Packets

One packet is one UDP datagram. All numbers are little-endian. Times are microseconds on the sender's own clock, which may start anywhere and wraps.

| Offset | Bytes | Field | |
|---:|---:|---|---|
| 0 | 4 | magic | `S3NP` |
| 4 | 2 | version | 1 |
| 6 | 1 | kind | Section 4 |
| 7 | 1 | sender | A player's slot, 0 to 5, or 255 for the relay |
| 8 | 16 | race | The race's identifier. Never used twice, also not for a rematch |
| 24 | 1 | number | The control message's number, 0 for other messages (section 6) |
| 25 | 1 | received | The number of the last control message taken, 0 for none |
| 26 | 4 | need tick | The next input tick the sender still wants from the receiver (section 7) |
| 30 | 4 | sent | When this packet was sent |
| 34 | 4 | echo sent | `sent` of the latest packet received, 0 for none |
| 38 | 4 | echo held | How long ago that one arrived. 2³²-1 for none, and then echo sent is 0 |
| 42 | | message | |

**Times wrap**, so they are only ever subtracted, modulo 2³². A round trip is `now - echo sent - echo held` on the clock of the side whose packet was echoed. When `echo held` is more than `now - echo sent`, the echo makes no sense and there is no round trip.

**Reading is strict.** A packet must be refused if it is cut short, has bytes left over, is larger than 1176 bytes, or has any field outside the limits given here. What is accepted has exactly one way to be written. The order of checks is size, magic, version, then the rest. The magic and the version keep their place in every version.

**1176, not 1200.** Datagrams of 1200 bytes get through everywhere. 24 bytes are left for sealing:

> **Where authentication goes.** Version 1 has none, so the relay must learn some other way which player a packet comes from, and an unsealed link is only fit for experiments. The sealed packet is planned as: bytes 0 to 23 in clear, an 8-byte datagram number, bytes 24 to the end encrypted, a 16-byte tag over all of it. The key is per race, player and direction, and comes from an authenticated lobby. The number gives a window against replays. It will be a new version.

The `sender` field is a claim. The relay must check it against the player it knows the packet to be from, and must refuse a packet whose race isn't that player's.

Limits: ticks go up to 2²⁴-1, 38 hours at 120 Hz. A range of ticks has its first tick and, as its end, the first one after it. The end isn't past 2²⁴-1 either.

## 4. Messages

| Kind | Name | From | Control | Meaning |
|---:|---|---|---|---|
| 0x01 | hello | player | yes | Its game and its pick |
| 0x02 | refuse | player | yes | It can't play this race |
| 0x03 | player-data | both | yes | `[SSX 3]` A piece of a player's data |
| 0x04 | race | relay | yes | What is raced |
| 0x05 | ready | player | yes | It has loaded that |
| 0x06 | start | relay | yes | When tick 0 runs |
| 0x10 | input | player | | Its samples |
| 0x11 | peer-input | relay | | Another player's samples (`forwarded`) |
| 0x12 | frames | relay | | Everyone's samples (`framed`) |
| 0x13 | state-hash | player | | The hash of its race so far |
| 0x14 | keep-alive | both | | Nothing but the fields above |
| 0x20 | quit | player | yes | It leaves |
| 0x21 | dropped | relay | yes | A player is out |
| 0x22 | result | player | yes | The race as it ended here |
| 0x23 | closed | relay | yes | The last word |

Every other kind must be refused.

### hello

| Bytes | Field | |
|---:|---|---|
| 32 | simulation | |
| 32 | content | |
| 8 | settings | |
| 1 | flags | Bit 0: fast math is on. Reported, not compared. Other bits 0 |
| 10 | pick | |

A **pick** is the character (1 byte, 0 to 9), the kind of loadout (1 byte) and its value (8 bytes). Kind 0 is a preset number up to 65535. Kind 1 is the FNV-1a hash of the player's data block.

### refuse

1 byte, why: 1 simulation, 2 content, 3 settings, 4 pick, 5 event (this game doesn't have the course, the event or a rider), 6 player data, 7 opening (the loaded races differ), 8 assignment (not the race the lobby gave the player).

### player-data `[SSX 3]`

Slot (1), piece (1), bytes. The block has 3140 bytes: pieces 0 and 1 have 1100, piece 2 has 940. They are sent in that order, for a pick with a block and only then.

### race

| Bytes | Field | |
|---:|---|---|
| 72 | simulation, content, settings | As in hello |
| 1 | profile | 1 play, 2 test |
| 1 | delivery | 1 forwarded, 2 framed |
| 2 | tick rate | Updates a second, 30 to 480 |
| 1 | ticks per sample | 1 to 8 |
| 1 | channels | Of every player's samples, 1 to 24 |
| 1 | course | As the lobby numbers them. Any value can be sent; a game without it refuses the race |
| 1 | mode | 0 race, 1 slope style, 2 half pipe, 3 big air, 4 rival time, 5 rival points |
| 2 | rules | The game's rule bits 0 to 9 |
| 1 | flags | Bit 0: ranked. Other bits 0 |
| 1 | difficulty | Of the computer's riders. Any value can be sent, as with the course |
| 1 + n | computer riders | A count, then a character (0 to 9) each. With the players at most 6 |
| 24 | random | Six 4-byte words: the state of the generator the race draws from |
| 1 | players | 2 to 6 |
| 18 each | player | Persona (8, no two the same), pick (10) |

### ready, start

ready: the race's digest (8), the hash of the loaded race (8, section 9). start: the relay's clock at tick 0 (4).

### input, peer-input

input: first tick (4), count (1, 1 to 64), samples. peer-input: the slot (1) first, then the same.

A **sample** is the channel count (1), a mask of the channels that aren't 0 (3), and the value (1) of each of those, lowest channel first. No bit past the count is set, and none of the values is 0. This is what the game itself sends. A sample equal to the one before it in the packet must be written as the single byte 255 instead.

### frames

First tick (4), lead (4, 2³²-1 for none), count (1, 1 to 64), then for each frame: a mask of the slots that have a sample (1), a mask of those that were filled in (1), and the samples by slot. 255 stands for a sample equal to the same slot's in the frame before it in this packet, and must be used for one. Every frame has at least one sample, and only slots with one can be filled in.

### state-hash

Ticks run (4), hash (8).

### dropped

Slot (1), the first tick without that player (4), reason (1): 0 quit, 1 silent, 2 bad packets.

### result

Ticks run (4), hash after them (8), count (1, 2 to 6), then for every rider by slot: outcome (1), finish tick (4), score (4, signed). The outcome is 0 finished, 1 did not finish, 2 riding, 3 quit, 4 dropped. The finish tick is the game's finish time in ticks with penalties, counted from the start line, and 0 exactly when the rider didn't finish.

### closed

Verdict (1), why (1): 0 agreed, 1 unconfirmed, 2 disputed, 3 no result, 4 refused, 5 left, 6 silent. The second byte is a reason from refuse with verdict 4, else 0.

## 5. What is raced

The relay sends one description of the race, once it has every player's hello and data. Nothing changes it afterwards, and a rematch is a new race with a new identifier.

- **Nothing is left open.** Choices like a rival challenge's course are made before it is sent. A game that doesn't know a value refuses the race.
- **Each player checks it**, in this order: `simulation`, `content` and `settings` against its own game, then its slot, persona, profile, ranking and delivery against the assignment from the lobby, then its own pick. The first that differs is the reason it refuses with. It must not trust the relay or the other player for this.
- **Ready means all of it.** A player that says ready has every other player's block that the race has, has checked its hash, and has loaded the described riders by slot. The opening hash alone doesn't show a wrong character. The relay takes no ready from a player that hasn't acknowledged the race and all of the others' data.
- **Slots** are the players in order, slot 0 the host, then the computer's riders.
- **random** replaces the seed. It is the generator's whole state, drawn by the server, so there is no expansion to agree on. It is set before anything loads. `[SSX 3]` It's the gameplay generator; the game sets its shuffle generator from it.
- **Tick 0** is the first update of the loaded race, before the countdown. Ticks count up from there without a break. `[SSX 3]` The game's own counter starts again at the start line.
- **digest** is the hash of the 16 bytes of the race's identifier and then the bytes of this message: `FNV1a64(datagram[8..24] + datagram[42..])`. The kind and the other header fields aren't in it. ready repeats it.

| Identity | Equal means |
|---|---|
| simulation | Both compute the same race. Any implementation that has been shown to match another may use its value. What goes into it is up to the implementation |
| content | The same game data, however it is stored |
| settings | The same value of every setting that changes a race. Opaque here |

**FNV-1a** is the 64-bit one everywhere here: start with `0xcbf29ce484222325`, and for each byte xor it in and multiply by `0x100000001b3`, modulo 2⁶⁴. It finds accidents, not cheats: anyone can make two inputs with the same hash.

The profile **play** is for people, and has exactly two players, 120 ticks a second, 3 ticks a sample, only preset 0 as loadout, rule bits 6 to 8 at most, and difficulty 1. A packet with any other play race must be refused. A **ranked** race is a play race without computer riders and with exactly the rule bits 6 to 8. `[SSX 3]` Bits 6 to 8 take out the icons' multiplier, points and power-ups. The profile **test** allows everything the fields can say.

Preset 0 is the character as a new game has it. Other presets aren't numbered yet, and adding one to the play profile is a new version. A data block is the game's own memory and nobody can say yet which values in it are legal, which is why only test races take one.

## 6. Control messages

Control messages are numbered 1, 2, 3 and so on, per sender and race, and are delivered once and in order:

- **One at a time.** A sender sends its oldest unacknowledged control message again every 100 ms until a packet comes back with its number in `received`. Then it goes on to the next. A repeat has the same number and the same message.
- **Every packet acknowledges.** If nothing else is going out, a side answers a control message at once with a keep-alive.
- **255 is the last number.** No race needs more than 23.

**Receiving a packet**, at both ends, in this order:

1. It reads without an error (section 3), and its race and sender are the right ones.
2. `received` is the number of a control message that was sent, or one before it. `need tick` is allowed (section 7).
3. A control message's number is the next one, or one that was taken before. The last one's number comes with the same message.
4. A message that wasn't taken before is allowed in this state (section 8) and by what it says.
5. The packet is taken: its message is acted on, its acknowledgements count where they are ahead of the ones before, and the link was heard from. A control message's number is now used.

**A packet that fails a step breaks the protocol and changes nothing at all.** It isn't acknowledged, its own acknowledgements don't count, the link wasn't heard from, and the number is still free for a message that is right. Loss, repeats and reordering never look like that, so the relay may take out a player that keeps doing it (reason 2). How many it allows is its own choice. A sender whose control message keeps being refused sees it as never acknowledged, so its link is lost after 10 seconds.

A control message that was taken before isn't acted on again, but the rest of its packet counts: it may bring a new acknowledgement. Once the race is closed at this end, or the player that sent the packet is out, step 4 is left out, and a message is only acknowledged.

`received` says that a message was taken, not what came of it. That is in the messages that follow.

A side that has sent nothing for 250 ms sends a keep-alive. New input from a player is acknowledged within 25 ms.

A link on which nothing was heard for 10 seconds, or on which a control message wasn't acknowledged for 10 seconds, is lost.

**Limits** are looked at after the packets that arrived at the same time: what comes exactly when a limit is up still counts.

## 7. Input

Samples, frames and the hash aren't control messages. Each packet carries everything the other side hasn't acknowledged, so the next packet makes up for a lost one.

**Sending.** A packet starts with the sample at the receiver's `need tick` and goes on with as many as fit, up to 64. Fewer are allowed. It goes out when there is a new sample, and every 25 ms while some are unacknowledged. A player's first sample is for tick 0. A player that reads its pad n ticks ahead sends released samples for those first, n divided by the ticks per sample, rounded up, and sends them as soon as it knows the start, not at tick 0.

**Receiving.** In this order:

1. The message has a place in this state, and the samples have the race's channel count.
2. The first tick is a multiple of the ticks per sample.
3. The end isn't too far ahead: for the relay 1 second past the race's clock, for a player 4 seconds past the tick it is at. The race's clock stands at 0 until tick 0.
4. Nothing is taken after a gap. That isn't an error: the sender starts from `need tick` anyway.
5. Samples for ticks that the receiver still keeps must be the same. If one differs, the packet breaks the protocol and nothing of it is taken. Samples for ticks before those are passed over unread: everyone has them, or their frame is closed.
6. The rest is new and is taken.

**Two acknowledgements.** `need tick` means different things in the two directions. From the relay it is about that player's own input. From a player it is the next tick it lacks: of the others' input, the one furthest behind, or of the frames. It is a multiple of the ticks per sample. A lower one than before is an old packet and changes nothing. One that is too high breaks the protocol:

| `need tick` | At most |
|---|---|
| From a player | The end of what was sent to it in packets, of each other player's input, or of the frames. What the relay has but didn't send yet doesn't count |
| From the relay, forwarded | The end of what this player sent in packets |
| From the relay, framed | That, or 4 seconds past the frames this player has, whichever is further: the relay goes on without samples that came too late or never. The player drops its samples before it and goes on sampling from there. A control message counts even when its packet's `need tick` is too high, as the start and dropped must come through; that `need tick` is then ignored |

**What has to be kept.** A side keeps what it sent until everyone who is still in has acknowledged it, and what it received until it was run. 4 seconds have to fit: 480 ticks at 120 Hz. `[SSX 3]` The game's own ring holds 60 ticks, so this has to live outside it.

**Falling behind.** More than 4 seconds are never under way. A player whose `need tick` is more than 4 seconds of ticks behind what the relay has for it, of the others' input or of frames, is out (silent), whatever else it still sends. A player whose own input goes unacknowledged that far has lost its link.

### forwarded

The relay passes each player's samples on as they come. A player runs a tick when it has every player's sample for it, and waits otherwise. One player's bad connection therefore stops both.

- **Silence.** If the input that is furthest behind hasn't grown for 2 seconds, counted from tick 0 at the earliest, that player is out. If several are equally far behind and none has grown, all of them are, in the order of their slots.
- **A player that goes ends the race** for everyone, at the first tick the relay has no input of it for. That is the tick in dropped. The others run up to it and report.

### framed

The relay closes the race sample by sample and sends every player the same frames. A player runs only what is in the frames, also for itself. This is specified and read by the Rust crate, but no relay does it yet.

- **A frame is one sample long.** It covers `ticks per sample` ticks from a multiple of that, so a held sample is never split.
- **Closing.** The relay closes frames in order. The one for tick t closes `ceil(t × 1,000,000 / tick rate)` microseconds after tick 0 on its own clock, or earlier if the sample of every player who is still in is there. A sample that arrives at exactly that time is in time. The relay must not show anyone a sample of a frame that isn't closed.
- **Filling in.** If a player's sample isn't there by then, the relay repeats that slot's sample of the frame before and marks the slot as filled. In the race's first frame it's a released sample, all 0. A closed frame never changes.
- **Late samples** for closed frames are passed over, also when they differ from what was filled in. The later ones in the same packet are taken as usual. So a button that was let go too late is let go in the next open frame.
- **Silence.** A player whose sample was filled in for 2 seconds without a break is out: after `ceil(2 × tick rate / ticks per sample)` frames, which is 80 in a play race.
- **Going.** For every reason, dropped has the first tick of the first frame that wasn't closed when the relay decided it, so it never splits a sample. No frame from there on has the slot, every frame before it does. The race goes on for the others.
- **Dropped and frames can overtake each other.** A player runs no frame that lacks a slot until dropped has said so. Until then it takes the frames before that one and leaves `need tick` there.
- **A player checks frames** before it runs them: a slot that is out or was never there has no sample, and a filled slot repeats the frame before, or is released in the first one. Dropped can't be for a tick before frames it already has. Anything else breaks the protocol.
- **Lead** is how long before its frame had to close the receiver's own sample first arrived, in microseconds, for the newest frame in the packet. It's none if that sample was filled in: the relay can't know yet how late it will be. It's 0 if it came just in time. The player sets how far ahead it reads its pad by this. How long it holds frames back before it runs them is a separate choice, against jitter on the way down.
- **The rider that is left behind** stays in the race's list of riders, in the state hash and in the result. From the first tick without its player its fields stay as they were after the last tick it was in, and it has no effect on the others.
- **The record** of a race is the frames as they were sent, fills included, with the race and dropped messages.

This protects a player from the other one's upload, not from its own download: a game still waits when frames don't reach it.

## 8. States

### A player

| State | Entered when | Repeats |
|---|---|---|
| joining | The link opens | hello, then its data if the pick has a block |
| loading | race arrived and fits (section 5) | |
| ready | The race is loaded: the riders are the described ones | ready |
| racing | start arrived | input, state-hash |
| reporting | The last tick was run | result, and input until all of it is acknowledged |
| leaving | It quit, or refused the race | quit or refuse |
| closed | closed arrived, or dropped for its own slot, or the link is lost | Goes on acknowledging for a second or two |

What it does with the relay's messages (`-` breaks the protocol and changes nothing):

| | race | player-data | start | peer-input / frames | keep-alive | dropped, another's | closed |
|---|---|---|---|---|---|---|---|
| **joining** | loading, or leaving with refuse | - | - | - | stays | - | closed |
| **loading** | - | stays, or leaving with refuse. `-` for a slot without a block | - | - | stays | - | closed |
| **ready** | - | - | racing | stays, takes it | stays | - | closed |
| **racing** | - | - | - | stays, takes it | stays | stays | closed |
| **reporting** | - | - | - | stays, takes it | stays | stays | closed |
| **leaving** | stays | stays | stays | stays | stays | stays | closed |
| **closed** | closed | closed | closed | closed | closed | closed | closed |

Only the kind of input the race's delivery has is taken. Dropped for a slot that is already out, or isn't a player's, or for a tick inside a sample or before input of that slot the player already has, breaks the protocol. So does input of a slot from the tick in its dropped on.

**Leaving after the report changes nothing.** The others may still need this player's last input to run the last tick. A player that goes back to its menu keeps this end going until it's closed, and sends no quit.

**The start is one moment.** A player works it out once, from the first start packet it gets: it is `at - sent` from now, less half the round trip. `at - sent` is read as a signed number, as the start may have passed. Half the round trip is rounded down to a microsecond, and is 0 if the packet has no echo that makes sense. Repeats don't move it. A player that hears of it after tick 0 starts late and catches up; the ticks don't move.

### The relay, forwarded

| State | Entered when | Repeats | Limit |
|---|---|---|---|
| joining | The relay opens | | 15 s, then closed (silent) |
| loading | Every player's hello and data are there and fit each other | race, then the others' data | 60 s, then closed (silent) |
| racing | Every player is ready with the same hash. Tick 0 is 2 s later | start, peer-input | 2 s of silence, 4 s behind (section 7) |
| reporting | The first result, or a player that goes | dropped, peer-input | 10 s, then closed with the reports there are |
| closed | The race is settled | closed | Until acknowledged, or the link is lost |

What it does with a player's messages:

| | hello | refuse | player-data | ready | input | state-hash | keep-alive | quit | result |
|---|---|---|---|---|---|---|---|---|---|
| **joining** | stays, or loading, or closed (refused) | - | as hello, after a hello with a block | - | - | - | stays | closed (left) | - |
| **loading** | - | closed (refused) | - | once, from a player that has acknowledged the race and the data: stays, or racing, or closed (refused) | - | - | stays | closed (left) | - |
| **racing** | - | - | - | - | stays, takes it | stays, compares | stays | reporting, sends dropped, or closed | reporting, or closed |
| **reporting** | - | - | - | - | stays, takes it | stays, compares | stays | stays, or closed | stays, or closed |
| **closed** | closed | closed | closed | closed | closed | closed | closed | closed | closed |

- A link that is lost counts as quit, with the reason silent.
- The relay stops acting on a player that is out, and only acknowledges it. It tells that player too, with dropped for its own slot.
- **ready** with another digest than the race's breaks the protocol. With another hash than the others' it closes the race (refused, opening).
- **quit** after the player's own result changes nothing.
- **result** again with the same content changes nothing. With other content it breaks the protocol, and the first one stands.

### The relay, framed

As above, with these differences:

| State | Entered when | Repeats | Limit |
|---|---|---|---|
| racing | As above | start, dropped, frames | 2 s of fills, 4 s behind (section 7) |
| reporting | The first result | dropped, frames | 10 s |

- **A player that goes** doesn't end the race. The relay sends dropped, and stays in racing while someone is left who hasn't reported. When nobody is left and nobody reported, it closes the race with no result.
- **In reporting** the relay still closes frames and sends them. Everyone finds the same last tick, so a player that is still in needs at most what is on its way.

## 9. State hash

A chain of FNV-1a hashes (section 5). Entry 0 is the loaded race before tick 0, entry n the race after n ticks. Each is a new hash over these bytes: the entry before (8), n (4), and the state. Before entry 0 it's the hash of nothing, `0xcbf29ce484222325`.

A difference in one tick therefore shows in the later hashes too. As with any hash of this size, two different races have the same one with a chance of 1 in 2⁶⁴, or if someone works for it. Different hashes mean that the games differed; they don't say who is right, and don't stop the race.

**On the way.** A player sends one every 60 ticks, once. It may get lost, and nobody misses it. The relay must refuse one for another tick, or for more ticks than it has sent this player the others' input for.

**Comparing.** The relay holds every hash against the others it has for the same number of ticks, whichever message they came in: entry 0 from ready, those on the way, and the one in the result. It keeps at least the latest 64 ticks with hashes; an older one that comes later isn't compared. What comes after the race is closed isn't either.

`[SSX 3]` The state is the random generator (24), the number of riders (4), and for each rider in slot order: position (x, y, z), rotation (x, y, z, w) and velocity (x, y, z) as ten IEEE 754 binary32 values, score (4, signed), finish tick (4, signed), did not finish (4, 0 or 1). Floats go in as their bits, so 0 and -0 are different.

## 10. The end

**The last tick** is the first one after which no player is still riding: each has finished, has not finished by the game's own rules, or is out. In a forwarded race it's also where a player that goes stops. It follows from the ticks and the dropped messages alone, so every game finds the same one, whatever its results screen does.

**A rider's outcome** is the first thing that happened to it within those ticks: the game's finish or did-not-finish, or going (quit for reason 0, dropped for the others). A player that goes after its finish has still finished. Riding is for computer riders, and for the players left in a forwarded race that ended early. If several players go there, the race was ended by the one with the lowest tick, of equal ones the one the relay named first, and the others count as riding: so it doesn't matter who has heard of them yet. Two riders can finish on the same tick.

**A race can end before tick 0**, with 0 ticks run, only because a player went. Nobody has finished or not finished then, and the hash is the one in ready.

**Score and finish tick** are the game's own values for the rider at the last tick, in every mode. The finish tick has the game's penalties in it and is counted from the start line, so it can be more than the ticks that were run, and the relay must not hold one against the other. `[SSX 3]` What the half pipe and big air leave in the two fields hasn't been checked yet.

**A report must fit the race**: every rider, no more ticks than the relay has sent this player the others' input for, and outcomes that agree with who is out. One that doesn't breaks the protocol and doesn't count. The player's own last input may still be missing at the relay. That doesn't count against the report.

When every player that is still in has reported, or the time is up, the relay closes the race. The first line that fits is the verdict:

| Verdict | When |
|---|---|
| disputed | Two hashes for the same tick differed, of any kind (section 9), or two reports did |
| no result | It started, and nobody reported |
| unconfirmed | The reports agree, but not every player of the race sent one |
| agreed | Every player sent the same report |
| refused, left, silent | It never started. A player taken out for bad packets before the start counts as silent |

The verdict is what the reports are worth as evidence. Whether a race counts for a ranking is a separate decision of the server, and even `agreed` only means that both players claim the same. The server keeps the result by race and slot, so that a report sent twice is stored once.

## 11. Who says what

| | Where |
|---|---|
| Login, picks, chat, event setup, rematch | The lobby. It is reliable and in order already |
| What is raced, start, who is out, results | This protocol |
| Pause, resync | Nobody. `[SSX 3]` The game's own messages for them aren't sent |
| Joining again after a lost link | Not in version 1 |

## 12. The wire and the game

### What only SSX 3 needs

A different lockstep game could use the packet, the control messages, the input rules, both deliveries, the states and the verdicts as they are, and would replace:

- the pick and the player's data block,
- course, mode, rules, difficulty, the ten characters and the limits of the play profile,
- the state that is hashed,
- score and finish tick in the result.

### What this document doesn't say

With it, another program can read and write every packet, and be a relay for any two games that agree with each other: a relay only compares `simulation`, `content`, `settings` and the hashes, and passes the rest on. A game that wants to race against another one also needs the same of these:

- how `simulation`, `content` and `settings` are made,
- which button or axis each channel is,
- the numbers of courses, rule bits and difficulties, and the handicaps, which are always the defaults,
- what preset 0 is, field by field,
- when the random state is set while loading, and how the shuffle generator comes from it.

For SSX 3 none of that is written down yet, apart from what is marked above. It belongs in a profile of its own with its own version and vectors, once a second game exists to check it against. Until then the only games with the same `simulation` are builds of the same source.

## 13. Versions and fixtures

1. One exact version per race, settled in the lobby.
2. A change to a message, to the hashed state, to a rule here, or to how the game plays a race that `simulation` doesn't cover is a new version. Numbers are never used again for something else.
3. A packet of another version is refused as such, whatever follows the version.
4. A stored race keeps its version, and readers of old versions stay.
5. New abilities that don't change version 1 are announced in `S3CAP`, never slipped into packets.

| Fixture | Contents |
|---|---|
| `packets.json` | Every message as bytes and as fields, and packets that must be refused with the kind of reason |
| `input.json` | One receiver of samples, step by step (section 7) |
| `hashes.json` | FNV-1a, digests with the name of their packet in `packets.json`, a data block, a chain of states |
| `lobby.json` | What a game makes of an offer, a server of an answer, and a game of a selection, and who can be paired (section 2). `build` is what the side that reads can do, the best first |
| `times.json` | When tick 0 is, from a start packet (section 8), and the frames a relay closes from samples as they arrive (section 7) |
| `sessions.json` | One end of a race, step by step: what it gets or does, whether that breaks the protocol, the state after it, and the control message it sends then |
| `manifest.json` | The hash of this document and of each file, and one over all of those |

The hex is what counts; the fields explain it. Packets with `codec_only` are there for their bytes: no race of two players has them like that. 64-bit numbers are text, because many JSON readers round them. In a session, `at` is milliseconds since the link opened, steps have their time limits checked after the action, and `closed:out:quit` means closed by a dropped for the player's own slot. Where a step has `out`, those are all the packets that go out at that step, to the byte; both ends' clocks are the same there, and start at 0. `run` lists the samples of every tick that can be run at that step, after which the next one can't. In `times.json` times are microseconds; a closing case has the arrivals from tick 0 on the relay's clock, and `until` is when it is looked at. The values are made up and none come from the game.

`files` in the manifest has each file's FNV-1a hash, and `revision` is the hash of the lines `name hash`, each with a line feed, sorted by name. Two repositories with the same `revision` have the same draft.

Run `tools/fixtures.py` after a change to this document or the script, and `tools/fixtures.py --check` to see that the files are what the script writes.
