# SSX 3 race protocol (S3NP), version 1

**Draft.** It can still change until a tag says otherwise, and both ends have to be built from the same commit until then. Nothing in this repository's server speaks it yet.

This is how two games and the relay between them run one online race. It is written so that another game or server could use it without looking at anyone's code.

**Sharing the format isn't enough to race each other.** Every game simulates the whole race by itself, so two games can only race if they compute the same thing from the same inputs, down to the last bit. The `simulation` field (section 5) stands for that.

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

Settled in the lobby before two players are paired, so two versions never meet in a race.

1. The lobby server's first reply (`@dir`) has two extra fields. A server of the original game doesn't send them.

   | Field | Value |
   |---|---|
   | `S3NP` | The exact versions it speaks, with commas: `1` or `1,2` |
   | `S3CAP` | What else it can do, with commas. Version 1 has `forwarded` and `framed` (section 7). Unknown words are skipped |

2. The player picks one version, and answers when it logs in (`auth`) with the same two fields: that one version, and the words both sides know.
3. The server only pairs players with the same version, and only for a delivery both of them have.

| What the player sees | What it does |
|---|---|
| No `S3NP`, server not known | A stock server. It never sends it anything of this protocol |
| No `S3NP` from a server that had it before, or that the player marked as one | Stop: "this server has changed". It must not fall back to stock |
| A version it speaks, and a word it knows | Race |
| Not its version, but a newer one | Stop: "update the game" |
| Only older versions, or no word it knows | Stop: "this server is too old" |
| Anything that isn't a list of numbers | Stop |

If the player's answer doesn't fit, the server sends its two fields again and closes the connection, so the player gets its reason from the same table. The reason can't come from the race link: a packet of another version isn't read past its version.

The lobby is plain TCP today. These fields are a hint, not proof of who the server is.

The lobby also gives each player the relay's address, the race's identifier, its slot, and what it needs to prove to the relay that a packet comes from it. Picks are made before the first packet of section 4; how players see each other's picks while they choose is the lobby's business.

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
| 25 | 1 | received | The number of the last control message received, 0 for none |
| 26 | 4 | need tick | The next input tick the sender still needs from the receiver (section 7) |
| 30 | 4 | sent | When this packet was sent |
| 34 | 4 | echo sent | `sent` of the latest packet received, 0 for none |
| 38 | 4 | echo held | How long ago that one arrived. 2³²-1 for none, and then echo sent is 0 |
| 42 | | message | |

A round trip is `now - echo sent - echo held`, on the clock of the side whose packet was echoed.

**Reading is strict.** A packet must be refused if it is cut short, has bytes left over, is larger than 1176 bytes, or has any field outside the limits given here. What is accepted has exactly one way to be written. The order of checks is size, magic, version, then the rest. The magic and the version keep their place in every version.

**1176, not 1200.** Datagrams of 1200 bytes get through everywhere. 24 bytes are left for sealing:

> **Where authentication goes.** Version 1 has none, so the relay must learn some other way which player a packet comes from, and an unsealed link is only fit for experiments. The sealed packet is planned as: bytes 0 to 23 in clear, an 8-byte datagram number, bytes 24 to the end encrypted, a 16-byte tag over all of it. The key is per race, player and direction, and comes from an authenticated lobby. The number gives a window against replays. It will be a new version.

The `sender` field is a claim. The relay must check it against the player it knows the packet to be from, and must refuse a packet whose race isn't that player's.

Limits: ticks go up to 2²⁴-1, 38 hours at 120 Hz.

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

1 byte, why: 1 simulation, 2 content, 3 settings, 4 pick, 5 event (this game doesn't have the course, the event or a rider), 6 player data, 7 opening (the loaded races differ).

### player-data `[SSX 3]`

Slot (1), piece (1), bytes. The block has 3140 bytes: pieces 0 and 1 have 1100, piece 2 has 940.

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

input: first tick (4), count (1, up to 64), samples. peer-input: the slot (1) first, then the same.

A **sample** is the channel count (1), a mask of the channels that aren't 0 (3), and the value (1) of each of those, lowest channel first. No bit past the count is set, and none of the values is 0. This is what the game itself sends. A sample equal to the one before it in the packet must be written as the single byte 255 instead.

### frames

First tick (4), lead (4, signed), count (1, up to 64), then for each frame: a mask of the slots that have a sample (1), a mask of those that were filled in (1), and the samples by slot. 255 stands for a sample equal to the same slot's in the frame before it in this packet, and must be used for one. Every frame has at least one sample, and only slots with one can be filled in.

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
- **Each player checks it** against its own game: `simulation`, `content`, `settings` and its own pick. It must not trust the relay or the other player for this.
- **Slots** are the players in order, slot 0 the host, then the computer's riders.
- **random** replaces the seed. It is the generator's whole state, drawn by the server, so there is no expansion to agree on. It is set before anything loads. `[SSX 3]` It's the gameplay generator; the game sets its shuffle generator from it.
- **Tick 0** is the first update of the loaded race, before the countdown. Ticks count up from there without a break. `[SSX 3]` The game's own counter starts again at the start line.
- **digest** is the 64-bit FNV-1a hash of the 16 bytes of the race's identifier and the bytes of this message. ready repeats it.

| Identity | Equal means |
|---|---|
| simulation | Both compute the same race. Any implementation that has been shown to match another may use its value. What goes into it is up to the implementation |
| content | The same game data, however it is stored |
| settings | The same value of every setting that changes a race. Opaque here |

**FNV-1a finds accidents, not cheats.** Anyone can make two inputs with the same hash.

The profile **play** is for people, and has exactly two players, 120 ticks a second, 3 ticks a sample, only presets as loadouts, rule bits 6 to 8 at most, and difficulty 1. A packet with any other play race must be refused. A **ranked** race is a play race without computer riders and with exactly the rule bits 6 to 8. `[SSX 3]` Bits 6 to 8 take out the icons' multiplier, points and power-ups. The profile **test** allows everything the fields can say.

Preset 0 is the character as a new game has it. Other presets aren't numbered yet. A data block is the game's own memory and nobody can say yet which values in it are legal, which is why only test races take one.

## 6. Control messages

Control messages are numbered 1, 2, 3 and so on, per sender and race, and are delivered once and in order:

- **One at a time.** A sender sends its oldest unacknowledged control message again every 100 ms until a packet comes back with its number in `received`. Then it goes on to the next. A repeat has the same number and the same message.
- **Every packet acknowledges.** If nothing else is going out, a side answers a control message at once with a keep-alive.
- **Repeats are harmless.** A number that was received before is acknowledged again and otherwise ignored.
- **Contradictions are refused.** The last number with another message, a skipped number, or an acknowledgement of something not sent breaks the protocol.

**A packet that breaks the protocol** changes nothing but the acknowledgements. Loss, repeats and reordering never look like that, so the relay may take out a player that keeps doing it (reason 2). How many it allows is its own choice.

A side that has sent nothing for 250 ms sends a keep-alive. New input from a player is acknowledged within 25 ms.

A link on which nothing was heard for 10 seconds, or on which a control message wasn't acknowledged for 10 seconds, is lost.

## 7. Input

Samples, frames and the hash aren't control messages. Each packet carries everything the other side hasn't acknowledged, so the next packet makes up for a lost one.

**Sending.** A packet starts with the sample at the receiver's `need tick` and goes on with as many as fit. It goes out when there is a new sample, and every 25 ms while some are unacknowledged. A player's first sample is for tick 0. A player that reads its pad some ticks ahead sends that many released samples first, and sends them as soon as it knows the start, not at tick 0.

**Receiving.** In this order:

1. The message has a place in this state, and the samples have the race's channel count.
2. The first tick is a multiple of the ticks per sample.
3. The end isn't past tick 2²⁴-1, and isn't too far ahead: for the relay 1 second past the race's clock, for a player 4 seconds past the tick it is at.
4. Nothing is taken after a gap. That isn't an error: the sender starts from `need tick` anyway.
5. Samples for ticks that are already there must be the same. If one differs, nothing of the packet is taken.
6. The rest is new and is taken.

**Two acknowledgements.** `need tick` means different things in the two directions. From the relay it is about that player's own input. From a player it is the next tick of the others' input it lacks, or of the frames. It must not be past what was sent.

**Keep enough history.** A side keeps what it sent until it's acknowledged, and at least 2 seconds have to fit: 240 ticks at 120 Hz. `[SSX 3]` The game's own ring holds 60 ticks, so this has to live outside it.

### forwarded

The relay passes each player's samples on as they come. A player runs a tick when it has every player's sample for it, and waits otherwise. One player's bad connection therefore stops both.

- **Silence.** If the input that is furthest behind hasn't grown for 2 seconds, counted from tick 0 at the earliest, that player is out.
- **A player that goes ends the race** for everyone, at the first tick the relay has no input of it for. That is the tick in dropped. The others run up to it and report.

### framed

The relay closes the race sample by sample and sends every player the same frames. A player runs only what is in the frames, also for itself. This is specified and read by the Rust crate, but no relay does it yet.

- **A frame is one sample long.** It covers `ticks per sample` ticks from a multiple of that, so a held sample is never split.
- **Closing.** The relay closes the frame for tick t at t ticks after tick 0 on its own clock, or earlier if every player's sample is there. It must not show anyone a sample of a frame that isn't closed.
- **Filling in.** If a player's sample isn't there by then, the relay repeats that slot's sample of the frame before and marks the slot as filled. In the race's first frame it's a released sample, all 0. What comes later for a closed frame is ignored, and the relay's `need tick` moves past it.
- **Silence.** A player whose sample was filled in for 2 seconds without a break is out. dropped has the first tick after the last filled frame, and later frames don't have the slot. The race goes on for the others.
- **Lead** is how long before its frame closed the receiver's own sample arrived, for the newest frame in the packet, and negative if it was late. The player sets how far ahead it reads its pad by this. How long it holds frames back before it runs them is a separate choice, against jitter on the way down.
- **Falling behind.** A player that hasn't acknowledged frames closed 4 seconds ago is out.
- **The record** of a race is the frames as they were sent, fills included, with the race and dropped messages.

This protects a player from the other one's upload, not from its own download: a game still waits when frames don't reach it.

## 8. States

### A player

| State | Entered when | Repeats |
|---|---|---|
| joining | The link opens | hello, then its data if the pick has a block |
| loading | race arrived and fits its own game | |
| ready | The race is loaded: the riders are the described ones | ready |
| racing | start arrived | input, state-hash |
| reporting | The last tick was run | input, then result |
| leaving | It quit, or refused the race | quit or refuse |
| closed | closed arrived, or dropped for its own slot, or the link is lost | Goes on acknowledging for a second or two |

What it does with the relay's messages (`-` breaks the protocol and changes nothing):

| | race | player-data | start | peer-input / frames | keep-alive | dropped, another's | closed |
|---|---|---|---|---|---|---|---|
| **joining** | loading, or leaving with refuse | - | - | - | stays | - | closed |
| **loading** | - | stays, or leaving with refuse | - | - | stays | - | closed |
| **ready** | - | - | racing | stays, takes it | stays | - | closed |
| **racing** | - | - | - | stays, takes it | stays | stays | closed |
| **reporting** | - | - | - | stays, takes it | stays | stays | closed |
| **leaving** | stays | stays | stays | stays | stays | stays | closed |
| **closed** | closed | closed | closed | closed | closed | closed | closed |

Only the kind of input the race's delivery has is taken. Dropped for a slot that is already out, or isn't a player's, breaks the protocol.

**The start is one moment.** A player works it out once, from the first start packet it gets: it is `at - sent` from now, less half the round trip. Repeats don't move it. A player that hears of it after tick 0 starts late and catches up; the ticks don't move.

### The relay

| State | Entered when | Repeats | Limit |
|---|---|---|---|
| joining | The relay opens | | 15 s, then closed (silent) |
| loading | Every player's hello and data are there and fit each other | race, then the others' data | 60 s, then closed (silent) |
| racing | Every player is ready with the same hash. Tick 0 is 2 s later | start, peer-input | 2 s of silence (section 7) |
| reporting | The first result, or a player that goes in a forwarded race | dropped, peer-input | 10 s, then closed with the reports there are |
| closed | The race is settled | closed | Until acknowledged, or the link is lost |

What it does with a player's messages:

| | hello | refuse | player-data | ready | input | state-hash | keep-alive | quit | result |
|---|---|---|---|---|---|---|---|---|---|
| **joining** | stays, or loading, or closed (refused) | - | as hello, after a hello with a block | - | - | - | stays | closed (left) | - |
| **loading** | - | closed (refused) | - | stays, or racing, or closed (refused) | - | - | stays | closed (left) | - |
| **racing** | - | - | - | - | stays, takes it | stays, compares | stays | reporting, sends dropped | reporting, or closed |
| **reporting** | - | - | - | - | stays, takes it | stays, compares | stays | stays, or closed | stays, or closed |
| **closed** | closed | closed | closed | closed | closed | closed | closed | closed | closed |

- A link that is lost counts as quit, with the reason silent.
- The relay stops acting on a player that is out, and only acknowledges it. It tells that player too, with dropped for its own slot.
- **ready** with another digest than the race's breaks the protocol. With another hash than the others' it closes the race (refused, opening).
- **quit** after the player's own result changes nothing.
- **result** again with the same content changes nothing. With other content it breaks the protocol, and the first one stands.

## 9. State hash

A 64-bit FNV-1a chain. Entry 0 is the loaded race before tick 0, entry n the race after n ticks. Each is the hash of the entry before (8; the empty hash for entry 0), n (4), and the state. A difference in one tick therefore stays in every later hash.

A player sends one every 60 ticks. The relay compares those for the same number of ticks. Equal hashes mean the races agree; different ones don't say who is right, and don't stop the race. The relay must refuse a hash for more ticks than it has the others' input for.

`[SSX 3]` The state is the random generator (24), the number of riders (4), and for each rider in slot order: position (3 floats), rotation (4), velocity (3), score (4), finish tick (4), did not finish (4, 0 or 1).

## 10. The end

**The last tick** is the first one after which no player is still riding: each has finished, has not finished by the game's own rules, or is out. In a forwarded race it's also where a player that goes stops. It follows from the ticks and the dropped messages alone, so every game finds the same one, whatever its results screen does.

**A rider's outcome** is the first thing that happened to it within those ticks: the game's finish or did-not-finish, or going (quit for reason 0, dropped for the others). A player that goes after its finish has still finished. Riding is for computer riders, and for the players left in a forwarded race that ended early. If several players go there, the race was ended by the one with the lowest tick, of equal ones the one the relay named first, and the others count as riding: so it doesn't matter who has heard of them yet. Two riders can finish on the same tick.

**A report must fit the race**: every rider, no more ticks than there is input for, and outcomes that agree with who is out. One that doesn't breaks the protocol and doesn't count.

When every player that is still in has reported, or the time is up, the relay closes the race:

| Verdict | When |
|---|---|
| disputed | Two hashes or two reports differed |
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

## 12. What only SSX 3 needs

A different lockstep game could use the packet, the control messages, the input rules, both deliveries, the states and the verdicts as they are, and would replace:

- the pick and the player's data block,
- course, mode, rules, difficulty, the ten characters and the limits of the play profile,
- the state that is hashed,
- score and finish tick in the result.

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
| `hashes.json` | FNV-1a, digests, a data block, a chain of states |
| `lobby.json` | What a player makes of a server's two fields |
| `sessions.json` | One end of a race, step by step: what it gets or does, whether that breaks the protocol, the state after it, and the control message it is then repeating |

The hex is what counts; the fields explain it. 64-bit numbers are text, because many JSON readers round them. In a session, `at` is milliseconds since the link opened, steps have their time limits checked after the action, and `closed:out:quit` means closed by a dropped for the player's own slot. The values are made up and none come from the game.

Run `tools/fixtures.py --check` to see that the files are what the script writes.
