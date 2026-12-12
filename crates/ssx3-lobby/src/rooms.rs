// SPDX-License-Identifier: MIT
//! Lobby rooms: who is where, room chat, private messages, challenges.
//!
//! Message shapes come from the game client's own handling of them (the
//! fields it sets when it sends, and the fields it reads from each reply
//! or push), not from a capture of another server:
//!
//! | Message | Fields |
//! | --- | --- |
//! | `peek` (client) | `NAME` room: look at a room without entering |
//! | `move` (client) | `NAME` room (empty: leave), `PASS` |
//! | `move` (reply) | `IDENT`, `NAME`, `COUNT`, `FLAGS`; `LIDENT`, `LCOUNT` for the room left |
//! | `room` (client) | `NAME` (`Channel.Room`), `PASS`: create a room |
//! | `mesg` (client) | `TEXT`; `PRIV` (recipient) and `ATTR` on a private one |
//! | `chal` (client) | `PERS` opponent (`*`: withdraw), `HOST` 1 or 0 |
//! | `user` (client) | `PERS`: one player's details |
//! | `+rom` | `I` id, `N` name, `H` host, `F` flags (`P`: password), `A`, `T` players, `L` limit, `P` ping; no `N`: room gone |
//! | `+who` | `N` me, `F`, `RI` room id, `RT` its players, `R` its name, `RF` |
//! | `+usr` | `I` id, `N` name, `A`, `P` ping, `F`, `S` stats, `R` room id, `X`; no `N`: player gone |
//! | `+msg` | `F` (`P` private, `B` broadcast), `N` sender, `T` text |
//!
//! The game pings the `A` of a `+usr`. It reads the `ADDR` of a `user`
//! reply as a number and takes the player to be online when that is above
//! zero, so it can't be empty or `0.0.0.0`.

use crate::{gsend_wire, State};
use ssx3_lobby_proto::Message;
use std::collections::HashMap;
use std::sync::Arc;

pub(crate) const MOVE: [u8; 4] = *b"move";
pub(crate) const PEEK: [u8; 4] = *b"peek";
pub(crate) const ROOM: [u8; 4] = *b"room";
pub(crate) const MESG: [u8; 4] = *b"mesg";
pub(crate) const USER: [u8; 4] = *b"user";
pub(crate) const WHO: [u8; 4] = *b"+who";
pub(crate) const USR: [u8; 4] = *b"+usr";
pub(crate) const MSG: [u8; 4] = *b"+msg";
const ZERO: [u8; 4] = [0; 4];

/// Players a room holds unless its creator's client says otherwise.
const ROOM_LIMIT: u32 = 32;
/// Rooms players may add on top of the configured ones.
const MAX_USER_ROOMS: usize = 64;

pub(crate) struct Room {
    pub id: u32,
    pub name: String,
    pub host: String,
    pub pass: String,
    /// A configured room: stays when empty.
    pub fixed: bool,
    pub members: Vec<String>,
}

pub(crate) struct Member {
    pub uid: u32,
    /// The address other players are given (`State::shown_addr`).
    pub addr: String,
    pub room: Option<u32>,
    /// The room this player is looking at from the room list.
    pub peek: Option<u32>,
    /// A standing challenge: opponent and whether this side hosts.
    pub chal: Option<(String, bool)>,
}

pub(crate) struct Rooms {
    pub rooms: Vec<Room>,
    pub members: HashMap<String, Member>,
    next_room: u32,
    next_uid: u32,
}

/// One message for one player.
pub(crate) type Out = (String, Vec<u8>);

/// A value as the client sent it, without the quotes it puts around
/// values that hold spaces.
pub(crate) fn unquote(v: &str) -> &str {
    v.strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(v)
}

fn quote(v: &str) -> String {
    if v.is_empty() || v.contains(' ') {
        format!("\"{v}\"")
    } else {
        v.to_string()
    }
}

fn wire(typ: [u8; 4], pairs: &[(&str, String)]) -> Vec<u8> {
    let refs: Vec<(&str, &str)> = pairs.iter().map(|(k, v)| (*k, v.as_str())).collect();
    ssx3_lobby_proto::encode(typ, ZERO, &refs, &[])
}

impl Rooms {
    pub(crate) fn new(fixed: &[String]) -> Self {
        let rooms = fixed
            .iter()
            .enumerate()
            .map(|(i, name)| Room {
                id: i as u32 + 1,
                name: name.clone(),
                host: "Mcomm".to_string(),
                pass: String::new(),
                fixed: true,
                members: Vec::new(),
            })
            .collect::<Vec<_>>();
        let next_room = rooms.len() as u32 + 1;
        Self {
            rooms,
            members: HashMap::new(),
            next_room,
            next_uid: 1,
        }
    }

    pub(crate) fn join(&mut self, persona: &str, addr: &str) {
        let uid = self.next_uid;
        self.next_uid += 1;
        self.members.insert(
            persona.to_string(),
            Member {
                uid,
                addr: addr.to_string(),
                room: None,
                peek: None,
                chal: None,
            },
        );
    }

    fn room(&self, id: u32) -> Option<&Room> {
        self.rooms.iter().find(|r| r.id == id)
    }

    fn rom(&self, room: &Room, addr: &str) -> Vec<u8> {
        wire(
            crate::types::ROM,
            &[
                ("I", room.id.to_string()),
                ("N", room.name.clone()),
                ("H", room.host.clone()),
                (
                    "F",
                    if room.pass.is_empty() { "CK" } else { "CKP" }.to_string(),
                ),
                ("A", addr.to_string()),
                ("T", room.members.len().to_string()),
                ("L", ROOM_LIMIT.to_string()),
                ("P", "10".to_string()),
            ],
        )
    }

    /// The room directory, one `+rom` each.
    pub(crate) fn directory(&self, addr: &str) -> Vec<Vec<u8>> {
        self.rooms.iter().map(|r| self.rom(r, addr)).collect()
    }

    /// `persona` as `viewer` sees them. The client refuses to act on a
    /// listed player whose flags hold `U`: the viewer's own entry.
    fn usr(&self, persona: &str, viewer: &str) -> Option<Vec<u8>> {
        let m = self.members.get(persona)?;
        Some(wire(
            USR,
            &[
                ("I", m.uid.to_string()),
                ("N", persona.to_string()),
                ("A", m.addr.clone()),
                ("P", "10".to_string()),
                ("F", if persona == viewer { "U" } else { "" }.to_string()),
                ("S", String::new()),
                ("R", m.room.unwrap_or(0).to_string()),
                ("X", String::new()),
            ],
        ))
    }

    fn usr_gone(&self, persona: &str) -> Option<Vec<u8>> {
        let m = self.members.get(persona)?;
        Some(wire(USR, &[("I", m.uid.to_string())]))
    }

    fn everyone(&self) -> Vec<String> {
        self.members.keys().cloned().collect()
    }

    /// Everyone who has `room` on screen: in it, or looking at it.
    fn watchers(&self, room: u32, but: &str) -> Vec<String> {
        self.members
            .iter()
            .filter(|(n, m)| n.as_str() != but && (m.room == Some(room) || m.peek == Some(room)))
            .map(|(n, _)| n.clone())
            .collect()
    }

    /// Take `persona` out of its room. Returns the room left (id and the
    /// count after) and what the others are told.
    fn leave(&mut self, persona: &str, addr: &str, out: &mut Vec<Out>) -> Option<(u32, usize)> {
        let id = self.members.get(persona)?.room?;
        let gone = self.usr_gone(persona);
        if let Some(m) = self.members.get_mut(persona) {
            m.room = None;
        }
        let (count, empty_user_room) = {
            let room = self.rooms.iter_mut().find(|r| r.id == id)?;
            room.members.retain(|n| n != persona);
            (room.members.len(), room.members.is_empty() && !room.fixed)
        };
        if let Some(gone) = gone {
            for to in self.watchers(id, persona) {
                out.push((to, gone.clone()));
            }
        }
        if empty_user_room {
            self.rooms.retain(|r| r.id != id);
            let w = wire(crate::types::ROM, &[("I", id.to_string())]);
            for to in self.everyone() {
                out.push((to, w.clone()));
            }
        } else if let Some(room) = self.room(id) {
            let w = self.rom(room, addr);
            for to in self.everyone() {
                out.push((to, w.clone()));
            }
        }
        Some((id, count))
    }

    /// `move`: into the named room, or out of the current one for an
    /// empty name. `Err` carries the reply's error tag.
    pub(crate) fn enter(
        &mut self,
        persona: &str,
        name: &str,
        pass: &str,
        addr: &str,
    ) -> Result<Vec<Out>, [u8; 4]> {
        let mut out = Vec::new();
        if !self.members.contains_key(persona) {
            return Err(*b"auth");
        }
        let target = if name.is_empty() {
            None
        } else {
            let room = self.rooms.iter().find(|r| r.name == name).ok_or(*b"nrom")?;
            if !room.pass.is_empty() && room.pass != pass {
                return Err(*b"pass");
            }
            if room.members.len() as u32 >= ROOM_LIMIT && !room.members.iter().any(|n| n == persona)
            {
                return Err(*b"full");
            }
            Some(room.id)
        };
        let current = self.members.get(persona).and_then(|m| m.room);
        let left = if current != target {
            self.leave(persona, addr, &mut out)
        } else {
            None
        };
        let mut reply: Vec<(&str, String)> = Vec::new();
        if let Some((id, count)) = left {
            reply.push(("LIDENT", id.to_string()));
            reply.push(("LCOUNT", count.to_string()));
        }
        let Some(id) = target else {
            reply.push(("IDENT", "0".to_string()));
            reply.push(("NAME", quote("")));
            reply.push(("COUNT", "0".to_string()));
            out.push((persona.to_string(), wire(MOVE, &reply)));
            out.push((
                persona.to_string(),
                wire(
                    WHO,
                    &[
                        ("N", persona.to_string()),
                        ("F", "U".to_string()),
                        ("RI", "0".to_string()),
                        ("RT", "0".to_string()),
                        ("R", quote("")),
                        ("RF", String::new()),
                    ],
                ),
            ));
            return Ok(out);
        };
        if current != target {
            if let Some(room) = self.rooms.iter_mut().find(|r| r.id == id) {
                room.members.push(persona.to_string());
            }
            if let Some(m) = self.members.get_mut(persona) {
                m.room = Some(id);
                m.peek = None;
            }
        }
        let room = self.room(id).ok_or(*b"nrom")?;
        let flags = if room.pass.is_empty() { "CK" } else { "CKP" };
        reply.push(("IDENT", id.to_string()));
        reply.push(("NAME", quote(&room.name)));
        reply.push(("COUNT", room.members.len().to_string()));
        reply.push(("FLAGS", flags.to_string()));
        out.push((persona.to_string(), wire(MOVE, &reply)));
        out.push((
            persona.to_string(),
            wire(
                WHO,
                &[
                    ("N", persona.to_string()),
                    ("F", "U".to_string()),
                    ("RI", id.to_string()),
                    ("RT", room.members.len().to_string()),
                    ("R", quote(&room.name)),
                    ("RF", flags.to_string()),
                ],
            ),
        ));
        // The mover sees everyone in the room; everyone with the room on
        // screen sees the mover; everyone sees the new count.
        for n in room.members.clone() {
            if let Some(w) = self.usr(&n, persona) {
                out.push((persona.to_string(), w));
            }
        }
        if current != target {
            if let Some(w) = self.usr(persona, "") {
                for to in self.watchers(id, persona) {
                    out.push((to, w.clone()));
                }
            }
            if let Some(room) = self.room(id) {
                let w = self.rom(room, addr);
                for to in self.everyone() {
                    out.push((to, w.clone()));
                }
            }
        }
        Ok(out)
    }

    /// `peek`: the players of a room, for someone looking at the list.
    pub(crate) fn peek(&mut self, persona: &str, name: &str) -> Vec<Out> {
        let mut out = Vec::new();
        let id = self.rooms.iter().find(|r| r.name == name).map(|r| r.id);
        let before = self.members.get(persona).and_then(|m| m.peek);
        // The players of the room looked at before go off the list.
        if let Some(old) = before.filter(|old| Some(*old) != id) {
            if let Some(room) = self.room(old) {
                for n in &room.members {
                    if let Some(w) = self.usr_gone(n) {
                        out.push((persona.to_string(), w));
                    }
                }
            }
        }
        if let Some(m) = self.members.get_mut(persona) {
            m.peek = id;
        }
        out.push((persona.to_string(), wire(PEEK, &[("NAME", quote(name))])));
        if let Some(room) = id.and_then(|id| self.room(id)) {
            for n in &room.members {
                if let Some(w) = self.usr(n, persona) {
                    out.push((persona.to_string(), w));
                }
            }
        }
        out
    }

    /// `room`: add a room. The creator's client moves into it afterwards.
    pub(crate) fn create(
        &mut self,
        persona: &str,
        name: &str,
        pass: &str,
        addr: &str,
    ) -> Result<Vec<Out>, [u8; 4]> {
        let ok = !name.is_empty()
            && name.len() <= 31
            && name.bytes().all(|b| (0x20..0x7f).contains(&b) && b != b'"');
        if !ok {
            return Err(*b"inam");
        }
        if self.rooms.iter().any(|r| r.name == name) {
            return Err(*b"dupl");
        }
        if self.rooms.iter().filter(|r| !r.fixed).count() >= MAX_USER_ROOMS {
            return Err(*b"many");
        }
        let id = self.next_room;
        self.next_room += 1;
        self.rooms.push(Room {
            id,
            name: name.to_string(),
            host: persona.to_string(),
            pass: pass.to_string(),
            fixed: false,
            members: Vec::new(),
        });
        let mut out = vec![(
            persona.to_string(),
            wire(ROOM, &[("NAME", quote(name)), ("IDENT", id.to_string())]),
        )];
        if let Some(room) = self.room(id) {
            let w = self.rom(room, addr);
            for to in self.everyone() {
                out.push((to, w.clone()));
            }
        }
        Ok(out)
    }

    /// `mesg`: room chat, or a private message when `to` names a player.
    pub(crate) fn message(&self, persona: &str, to: &str, text: &str, attr: &str) -> Vec<Out> {
        let mut out = vec![(persona.to_string(), wire(MESG, &[]))];
        let attr: String = attr.chars().filter(|c| c.is_ascii_alphanumeric()).collect();
        if !to.is_empty() {
            if self.members.contains_key(to) {
                let w = wire(
                    MSG,
                    &[
                        ("F", format!("P{attr}")),
                        ("N", persona.to_string()),
                        ("T", quote(text)),
                    ],
                );
                out.push((to.to_string(), w));
            }
            return out;
        }
        let Some(room) = self
            .members
            .get(persona)
            .and_then(|m| m.room)
            .and_then(|id| self.room(id))
        else {
            return out;
        };
        let w = wire(
            MSG,
            &[("F", attr), ("N", persona.to_string()), ("T", quote(text))],
        );
        for n in &room.members {
            out.push((n.clone(), w.clone()));
        }
        out
    }

    /// `chal`: record or withdraw a challenge. Returns the pair to start
    /// (host first) once both players have challenged each other and
    /// exactly one of them hosts.
    pub(crate) fn challenge(
        &mut self,
        persona: &str,
        opponent: &str,
        host: bool,
    ) -> Option<(String, String)> {
        let me = self.members.get_mut(persona)?;
        if opponent.is_empty() || opponent == "*" || opponent == persona {
            me.chal = None;
            return None;
        }
        me.chal = Some((opponent.to_string(), host));
        let theirs = self.members.get(opponent)?.chal.clone()?;
        if theirs.0 != persona || theirs.1 == host {
            return None;
        }
        for n in [persona, opponent] {
            if let Some(m) = self.members.get_mut(n) {
                m.chal = None;
            }
        }
        Some(if host {
            (persona.to_string(), opponent.to_string())
        } else {
            (opponent.to_string(), persona.to_string())
        })
    }

    /// `user`: one player's details.
    pub(crate) fn user(&self, persona: &str) -> Option<Vec<u8>> {
        let m = self.members.get(persona)?;
        let room = m.room.and_then(|id| self.room(id));
        Some(wire(
            USER,
            &[
                ("PERS", persona.to_string()),
                ("STAT", String::new()),
                ("RANK", "0".to_string()),
                ("ADDR", m.addr.clone()),
                ("ROOM", quote(room.map(|r| r.name.as_str()).unwrap_or(""))),
            ],
        ))
    }

    /// A player's connection ended.
    pub(crate) fn drop_member(&mut self, persona: &str, addr: &str) -> Vec<Out> {
        let mut out = Vec::new();
        self.leave(persona, addr, &mut out);
        self.members.remove(persona);
        for m in self.members.values_mut() {
            if m.chal.as_ref().is_some_and(|c| c.0 == persona) {
                m.chal = None;
            }
        }
        out.retain(|(to, _)| to != persona);
        out
    }
}

/// Send each message to its player, in order.
pub(crate) async fn deliver(state: &Arc<State>, out: Vec<Out>) {
    for (to, wire) in out {
        let writer = state
            .games
            .lock()
            .unwrap()
            .get(&to)
            .map(|g| g.writer.clone());
        if let Some(wr) = writer {
            let _ = gsend_wire(&wr, &wire).await;
        }
    }
}

/// An error reply: the request's tag with the error as its second word.
pub(crate) fn refusal(msg: &Message, err: [u8; 4]) -> Vec<u8> {
    ssx3_lobby_proto::encode(msg.typ, err, &[], &[])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rooms() -> Rooms {
        let mut r = Rooms::new(&["Beginner.Peak 1".to_string(), "Advanced.Peak 2".to_string()]);
        r.join("ann", "192.0.2.1");
        r.join("bob", "192.0.2.2");
        r
    }

    fn tags(out: &[Out], to: &str) -> Vec<String> {
        out.iter()
            .filter(|(n, _)| n == to)
            .map(|(_, w)| String::from_utf8_lossy(&w[..4]).into_owned())
            .collect()
    }

    fn body(w: &[u8]) -> String {
        String::from_utf8_lossy(&w[12..w.len() - 1]).into_owned()
    }

    #[test]
    fn enter_tells_the_mover_and_the_room() {
        let mut r = rooms();
        let out = r.enter("ann", "Beginner.Peak 1", "", "192.0.2.9").unwrap();
        assert_eq!(tags(&out, "ann"), ["move", "+who", "+usr", "+rom"]);
        assert_eq!(tags(&out, "bob"), ["+rom"]);
        let out = r.enter("bob", "Beginner.Peak 1", "", "192.0.2.9").unwrap();
        // bob: the reply, himself in the room, both players, the count.
        assert_eq!(tags(&out, "bob"), ["move", "+who", "+usr", "+usr", "+rom"]);
        // ann, already there: bob arrives, the count.
        assert_eq!(tags(&out, "ann"), ["+usr", "+rom"]);
        let reply = body(&out[0].1);
        assert!(
            reply.contains("IDENT=1\n") && reply.contains("COUNT=2\n"),
            "{reply}"
        );
    }

    /// The client will not act on a listed player flagged `U`, so only
    /// the viewer's own entry carries it.
    #[test]
    fn only_the_viewers_own_entry_is_flagged() {
        let mut r = rooms();
        r.enter("ann", "Beginner.Peak 1", "", "192.0.2.9").unwrap();
        let out = r.enter("bob", "Beginner.Peak 1", "", "192.0.2.9").unwrap();
        let usr = |to: &str, who: &str| {
            out.iter()
                .filter(|(n, w)| n == to && &w[..4] == b"+usr")
                .map(|(_, w)| body(w))
                .find(|b| b.contains(&format!("N={who}\n")))
                .unwrap()
        };
        assert!(usr("bob", "bob").contains("F=U\n"));
        assert!(usr("bob", "ann").contains("F=\n"));
        assert!(usr("ann", "bob").contains("F=\n"));
    }

    #[test]
    fn leaving_names_the_room_left_and_removes_the_player() {
        let mut r = rooms();
        r.enter("ann", "Beginner.Peak 1", "", "a").unwrap();
        r.enter("bob", "Beginner.Peak 1", "", "a").unwrap();
        let out = r.enter("bob", "", "", "a").unwrap();
        let reply = body(
            &out.iter()
                .find(|(n, w)| n == "bob" && &w[..4] == b"move")
                .unwrap()
                .1,
        );
        assert!(
            reply.contains("LIDENT=1\n") && reply.contains("LCOUNT=1\n"),
            "{reply}"
        );
        let gone = out
            .iter()
            .find(|(n, w)| n == "ann" && &w[..4] == b"+usr")
            .unwrap();
        assert!(!body(&gone.1).contains("N="));
        assert_eq!(r.rooms[0].members, ["ann"]);
    }

    #[test]
    fn unknown_room_wrong_password_and_duplicates_are_refused() {
        let mut r = rooms();
        assert_eq!(r.enter("ann", "Nowhere", "", "a").unwrap_err(), *b"nrom");
        r.create("ann", "Beginner.Mine", "pw", "a").unwrap();
        assert_eq!(
            r.create("bob", "Beginner.Mine", "", "a").unwrap_err(),
            *b"dupl"
        );
        assert_eq!(
            r.enter("bob", "Beginner.Mine", "no", "a").unwrap_err(),
            *b"pass"
        );
        assert!(r.enter("bob", "Beginner.Mine", "pw", "a").is_ok());
    }

    #[test]
    fn a_created_room_goes_when_its_last_player_leaves() {
        let mut r = rooms();
        r.create("ann", "Beginner.Mine", "", "a").unwrap();
        r.enter("ann", "Beginner.Mine", "", "a").unwrap();
        assert_eq!(r.rooms.len(), 3);
        let out = r.drop_member("ann", "a");
        assert_eq!(r.rooms.len(), 2);
        let gone = out
            .iter()
            .find(|(n, w)| n == "bob" && &w[..4] == b"+rom")
            .unwrap();
        assert!(!body(&gone.1).contains("N="));
    }

    #[test]
    fn chat_reaches_the_room_and_private_messages_one_player() {
        let mut r = rooms();
        r.enter("ann", "Beginner.Peak 1", "", "a").unwrap();
        r.enter("bob", "Beginner.Peak 1", "", "a").unwrap();
        let out = r.message("ann", "", "hello there", "");
        assert_eq!(tags(&out, "ann"), ["mesg", "+msg"]);
        assert_eq!(tags(&out, "bob"), ["+msg"]);
        let out = r.message("ann", "bob", "challenge 1 2", "N3");
        assert_eq!(tags(&out, "ann"), ["mesg"]);
        assert!(body(&out[1].1).starts_with("F=PN3\nN=ann\nT=\"challenge 1 2\"\n"));
    }

    #[test]
    fn a_challenge_starts_when_both_agree_on_one_host() {
        let mut r = rooms();
        assert_eq!(r.challenge("ann", "bob", true), None);
        assert_eq!(r.challenge("bob", "ann", true), None); // two hosts
        assert_eq!(
            r.challenge("bob", "ann", false),
            Some(("ann".to_string(), "bob".to_string()))
        );
        assert_eq!(r.challenge("ann", "bob", true), None); // cleared
        r.challenge("bob", "*", false);
        assert_eq!(
            r.challenge("bob", "ann", false),
            Some(("ann".into(), "bob".into()))
        );
    }

    #[test]
    fn peeking_lists_a_room_and_clears_the_one_before() {
        let mut r = rooms();
        r.enter("ann", "Beginner.Peak 1", "", "a").unwrap();
        let out = r.peek("bob", "Beginner.Peak 1");
        assert_eq!(tags(&out, "bob"), ["peek", "+usr"]);
        let out = r.peek("bob", "Advanced.Peak 2");
        assert_eq!(tags(&out, "bob"), ["+usr", "peek"]);
        assert!(!body(&out[0].1).contains("N="));
    }
}
