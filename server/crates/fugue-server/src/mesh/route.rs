//! Distance in hops, with a full path vector to reject cycles on receipt.
//! One complete snapshot per link; withdrawals are implicit. Parallel links
//! are tracked separately so an old socket cannot remove a newer route.
use super::*;
use axum::http::uri::Authority;
use std::collections::HashSet;

pub(super) const OPEN: u8 = 1;
pub(super) const HANDSHAKE: u8 = 2;
pub(super) const DATA: u8 = 3;
pub(super) const MAX_NODES: usize = 512;

pub(super) struct Packet {
    pub src: Uuid,
    pub dst: Uuid,
    pub stream: Uuid,
    pub ttl: u8,
    pub kind: u8,
    pub bytes: Vec<u8>,
}
impl Packet {
    pub fn encode(self) -> Vec<u8> {
        let mut raw = Vec::with_capacity(self.bytes.len() + 50);
        raw.extend([self.kind, self.ttl]);
        for v in [self.src, self.dst, self.stream] {
            raw.extend_from_slice(v.as_bytes());
        }
        raw.extend(self.bytes);
        raw
    }
    pub fn decode(raw: &[u8]) -> Result<Self> {
        ensure!(
            raw.len() >= 50 && raw.len() <= MAX_PACKET && matches!(raw[0], OPEN | HANDSHAKE | DATA)
        );
        ensure!((1..=MAX_HOPS).contains(&(raw[1] as usize)));
        Ok(Self {
            kind: raw[0],
            ttl: raw[1],
            src: Uuid::from_slice(&raw[2..18])?,
            dst: Uuid::from_slice(&raw[18..34])?,
            stream: Uuid::from_slice(&raw[34..50])?,
            bytes: raw[50..].to_vec(),
        })
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Route {
    pub name: String,
    pub path: Vec<Uuid>,
}

struct Neighbour {
    id: Uuid,
    url: Option<String>,
    local_authority: Option<Authority>,
    tx: mpsc::Sender<Packet>,
    offered: BTreeMap<Uuid, Route>,
}
#[derive(Default)]
pub(super) struct Table {
    links: BTreeMap<Uuid, Neighbour>,
    best: BTreeMap<Uuid, (Uuid, Route)>,
}

impl Table {
    pub fn address(&self, id: Uuid) -> Option<String> {
        let link = self
            .links
            .values()
            .filter(|l| l.id == id)
            .find_map(|l| l.url.as_ref())?;
        Some(
            link.trim_end_matches("/v1/mesh")
                .replacen("wss://", "https://", 1)
                .replacen("ws://", "http://", 1),
        )
    }
    // Old peers return their entire address book, including the address
    // they used to reach us. Scope the hint to that authenticated neighbour
    // and the lifetime of its link. Relay paths and SSH are separate services.
    pub fn points_back_to_us(&self, source: Uuid, address: &str) -> bool {
        let Some(authority) = address
            .strip_prefix("http://")
            .or_else(|| address.strip_prefix("https://"))
        else {
            return false;
        };
        self.links.values().any(|link| {
            link.id == source
                && link
                    .local_authority
                    .as_ref()
                    .is_some_and(|local| local.as_str().eq_ignore_ascii_case(authority))
        })
    }
    pub fn connected(&self, url: &str) -> bool {
        self.links.values().any(|l| l.url.as_deref() == Some(url))
    }
    pub fn routes(&self) -> impl Iterator<Item = (Uuid, &Route)> {
        self.best.iter().map(|(&id, (_, r))| (id, r))
    }
    pub fn clear(&mut self) {
        self.links.clear();
        self.best.clear();
    }
    pub fn add(
        &mut self,
        link: Uuid,
        id: Uuid,
        url: Option<String>,
        local_authority: Option<Authority>,
        tx: mpsc::Sender<Packet>,
    ) -> Result<()> {
        ensure!(self.links.len() < MAX_LINKS);
        self.links.insert(
            link,
            Neighbour {
                id,
                url,
                local_authority,
                tx,
                offered: BTreeMap::new(),
            },
        );
        Ok(())
    }
    pub fn replace(&mut self, me: Uuid, link: Uuid, routes: Vec<Route>) -> Result<bool> {
        let neighbour = self.links.get_mut(&link).context("link closed")?;
        let mut offered = BTreeMap::new();
        ensure!(routes.len() <= MAX_NODES);
        for route in routes {
            ensure!(valid_name(&route.name) && route.path.first() == Some(&neighbour.id));
            ensure!(
                route.path.len() <= MAX_HOPS
                    && route.path.iter().collect::<HashSet<_>>().len() == route.path.len()
            );
            if !route.path.contains(&me) {
                ensure!(offered.insert(*route.path.last().unwrap(), route).is_none());
            }
        }
        ensure!(offered.contains_key(&neighbour.id));
        neighbour.offered = offered;
        Ok(self.rebuild())
    }
    pub fn remove(&mut self, link: Uuid) -> bool {
        self.links.remove(&link);
        self.rebuild()
    }
    fn rebuild(&mut self) -> bool {
        let mut next = BTreeMap::<Uuid, (Uuid, Route)>::new();
        for (&link, neighbour) in &self.links {
            for (&id, r) in &neighbour.offered {
                let rank = |r: &Route| (r.path.len(), r.path[0]);
                if next.get(&id).is_none_or(|(_, old)| rank(r) < rank(old)) {
                    next.insert(id, (link, r.clone()));
                }
            }
        }
        if next == self.best {
            return false;
        }
        self.best = next;
        true
    }
    pub fn advertisements(&self, me: Uuid, name: String) -> Vec<Route> {
        let mut out = vec![Route {
            name,
            path: vec![me],
        }];
        for (_, r) in self
            .routes()
            .filter(|(_, r)| r.path.len() < MAX_HOPS)
            .take(MAX_NODES - 1)
        {
            let mut item = r.clone();
            item.path.insert(0, me);
            out.push(item)
        }
        out
    }
}

impl Mesh {
    pub(super) fn send(&self, packet: Packet) -> bool {
        let t = self.table.lock();
        let Some((link, _)) = t.best.get(&packet.dst) else {
            return false;
        };
        // Never block a link reader on an unrelated slow stream. Endpoints
        // retain and retransmit unacknowledged ciphertext under backpressure.
        t.links[link].tx.try_send(packet).is_ok()
    }
    pub(super) fn route(self: &Arc<Self>, mut packet: Packet) {
        if packet.src == self.id || packet.src == packet.dst {
            return;
        }
        if packet.dst != self.id {
            if packet.ttl > 1 {
                packet.ttl -= 1;
                self.send(packet);
            }
            return;
        }
        if packet.kind == OPEN {
            if packet.bytes.len() <= 128 {
                stream::accept(self, packet);
            }
        } else if let Some(tx) = self.sessions.lock().get(&(packet.src, packet.stream)) {
            let _ = tx.try_send(packet);
        }
    }
}
