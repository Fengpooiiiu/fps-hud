//! FishHUD 的 WireGuard 回环对端：给没有 Network Extension 权限的签名用。
//!
//! 免费证书签出来的 FishHUD 自己没有 VPN 权限，内置的 Packet Tunnel 起不来。
//! 这里换一条路：App 生成一条 WireGuard 配置（.conf）给 WireGuard App 导入并打开，
//! 那条隧道只把 10.7.0.1 送进来；这个模块在 `127.0.0.1:51821` 当 WireGuard 的对端，
//! 解出 IPv4 包，把源地址和目的地址对调（端口不动）再加密送回去。WireGuard App
//! 把它写回隧道接口，系统 TCP 栈照样当成「10.7.0.1 发往本机」，和内置隧道的
//! 地址镜像是同一个思路。
//!
//! 协议是 WireGuard 的 Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s，不带 cookie——
//! 只监听 127.0.0.1，只有本机能发进来。实现参考了 AltLoad（mirazbakis/AltLoad,
//! core/src/loopback.rs）的开源做法；密钥和端口是 FishHUD 自己的，不跟
//! SideStore/AltLoad 的 51820 共用。

use std::collections::HashMap;
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use base64::Engine as _;
use blake2::digest::{FixedOutput, KeyInit, Mac, Update};
use blake2::{Blake2s256, Blake2sMac};
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hmac::SimpleHmac;
use x25519_dalek::{PublicKey, StaticSecret};

/// WireGuard 配置里的 Endpoint 端口（避开 SideStore/AltLoad 用的 51820）。
pub const PORT: u16 = 51821;

/// 这一端（本机响应端）的固定私钥。
const SERVER_PRIVATE: &str = "QfH120/Bkxr6HZ+vesAIRb7DucRKqsEW5eomK0dm0+o=";
/// 响应端公钥（上面私钥推出来的）。
const SERVER_PUBLIC: &str = "zi4bCW7sXobvbzmYTxDrrkpBrxe7Sx4+qLJpmbL86W8=";
/// 配置里客户端那一侧的固定私钥。
const CLIENT_PRIVATE: &str = "tJHAM7wqDgb8FnJq4yGHygCe79n7Py3CAxMKx1PsRoE=";
/// 客户端公钥（由上面的私钥推出）。
const CLIENT_PUBLIC: &str = "oFP7i9BCqvdlDNxTo3bvOcE36ReO7Lg6zE4QSZFc4y4=";

/// 交给 WireGuard App 导入的配置文本。
///
/// 密钥写死是有意的：socket 只监听 127.0.0.1，隧道只在同一台设备里回环，
/// 没有需要保密的对象；固定下来这次生成的配置以后也能一直用。
/// 不写 DNS，也不写 PersistentKeepalive（后者会让 WireGuard 在 App 没开着时
/// 也反复发起握手）。
pub fn config_text() -> String {
    format!(
        "[Interface]\n\
         PrivateKey = {CLIENT_PRIVATE}\n\
         Address = 10.7.1.1/24\n\
         \n\
         [Peer]\n\
         PublicKey = {SERVER_PUBLIC}\n\
         AllowedIPs = 10.7.0.1/32\n\
         Endpoint = 127.0.0.1:{PORT}\n"
    )
}

// ---------------------------------------------------------------- primitives

const CONSTRUCTION: &[u8] = b"Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s";
const IDENTIFIER: &[u8] = b"WireGuard v1 zx2c4 Jason@zx2c4.com";
const LABEL_MAC1: &[u8] = b"mac1----";

fn key32(b64: &str) -> [u8; 32] {
    let v = base64::engine::general_purpose::STANDARD
        .decode(b64)
        .expect("built-in key");
    v.try_into().expect("32-byte key")
}

fn hash(parts: &[&[u8]]) -> [u8; 32] {
    let mut h = Blake2s256::default();
    for p in parts {
        Update::update(&mut h, p);
    }
    h.finalize_fixed().into()
}

fn hmac(key: &[u8], parts: &[&[u8]]) -> [u8; 32] {
    let mut m = <SimpleHmac<Blake2s256> as KeyInit>::new_from_slice(key).expect("any key length");
    for p in parts {
        Mac::update(&mut m, p);
    }
    m.finalize().into_bytes().into()
}

/// WireGuard 的 KDF：n 个输出，HMAC-BLAKE2s 链式。
fn kdf<const N: usize>(key: &[u8; 32], input: &[u8]) -> [[u8; 32]; N] {
    let prk = hmac(key, &[input]);
    let mut out = [[0u8; 32]; N];
    let mut prev: Vec<u8> = Vec::new();
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = hmac(&prk, &[&prev, &[(i + 1) as u8]]);
        prev = slot.to_vec();
    }
    out
}

fn mac1(key: &[u8; 32], msg: &[u8]) -> [u8; 16] {
    let mut m = <Blake2sMac<blake2::digest::consts::U16> as KeyInit>::new_from_slice(key)
        .expect("32-byte key");
    Mac::update(&mut m, msg);
    m.finalize().into_bytes().into()
}

fn nonce(counter: u64) -> Nonce {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&counter.to_le_bytes());
    Nonce::from(n)
}

fn seal(key: &[u8; 32], counter: u64, plain: &[u8], aad: &[u8]) -> Vec<u8> {
    ChaCha20Poly1305::new(Key::from_slice(key))
        .encrypt(&nonce(counter), Payload { msg: plain, aad })
        .expect("chacha20poly1305 encrypt")
}

fn open(key: &[u8; 32], counter: u64, sealed: &[u8], aad: &[u8]) -> Option<Vec<u8>> {
    ChaCha20Poly1305::new(Key::from_slice(key))
        .decrypt(&nonce(counter), Payload { msg: sealed, aad })
        .ok()
}

// ---------------------------------------------------------------- responder

struct Session {
    their_index: u32,
    send_key: [u8; 32],
    recv_key: [u8; 32],
    send_counter: u64,
    /// 见过的最大计数器，以及它下面 64 个，用来防重放。
    recv_max: u64,
    recv_window: u64,
    peer: SocketAddr,
    created: Instant,
}

impl Session {
    fn accept_counter(&mut self, c: u64) -> bool {
        if c > self.recv_max || (self.recv_max == 0 && self.recv_window == 0) {
            let shift = c.saturating_sub(self.recv_max);
            self.recv_window = if shift >= 64 { 0 } else { self.recv_window << shift };
            self.recv_window |= 1;
            self.recv_max = c;
            return true;
        }
        let back = self.recv_max - c;
        if back >= 64 || self.recv_window & (1 << back) != 0 {
            return false;
        }
        self.recv_window |= 1 << back;
        true
    }

    /// 把 `packet`（已补齐）当成这个会话的一条消息发出去。
    fn seal_packet(&mut self, packet: &[u8]) -> Vec<u8> {
        let c = self.send_counter;
        self.send_counter += 1;
        let sealed = seal(&self.send_key, c, packet, &[]);
        let mut out = Vec::with_capacity(16 + sealed.len());
        out.extend_from_slice(&[4, 0, 0, 0]);
        out.extend_from_slice(&self.their_index.to_le_bytes());
        out.extend_from_slice(&c.to_le_bytes());
        out.extend_from_slice(&sealed);
        out
    }
}

struct Responder {
    private: StaticSecret,
    public: [u8; 32],
    peer_public: [u8; 32],
    mac1_key: [u8; 32],
    peer_mac1_key: [u8; 32],
    /// 我们的 index → 会话。重密钥之后旧会话留一会儿，让还在路上的包也能解。
    sessions: HashMap<u32, Session>,
    /// 对方最新的 TAI64N 时间戳，防重放握手。
    last_timestamp: [u8; 12],
    /// 这一端主动发起的握手，等对方回应。
    pending: Option<Pending>,
    last_initiation: Option<Instant>,
}

/// 这一端发出去、还在等回音的握手：回音要靠这些东西校验。
struct Pending {
    our_index: u32,
    ephemeral: StaticSecret,
    c: [u8; 32],
    h: [u8; 32],
}

/// 这一端主动发起握手的间隔下限。
const INITIATE_EVERY: Duration = Duration::from_secs(2);

impl Responder {
    fn new() -> Self {
        let private = StaticSecret::from(key32(SERVER_PRIVATE));
        let public = PublicKey::from(&private).to_bytes();
        let peer_public = key32(CLIENT_PUBLIC);
        Self {
            private,
            public,
            peer_public,
            mac1_key: hash(&[LABEL_MAC1, &public]),
            peer_mac1_key: hash(&[LABEL_MAC1, &peer_public]),
            sessions: HashMap::new(),
            last_timestamp: [0; 12],
            pending: None,
            last_initiation: None,
        }
    }

    /// 收到一个 UDP 包；要回什么就返回什么。
    fn handle(&mut self, data: &[u8], from: SocketAddr) -> Option<Vec<u8>> {
        match data.first()? {
            1 if data.len() == 148 => self.initiation(data, from),
            2 if data.len() == 92 => self.response(data, from),
            4 if data.len() >= 32 => self.transport(data, from),
            _ => None,
        }
    }

    fn initiation(&mut self, msg: &[u8], from: SocketAddr) -> Option<Vec<u8>> {
        if mac1(&self.mac1_key, &msg[..116]) != msg[116..132] {
            return None;
        }
        let their_index = u32::from_le_bytes(msg[4..8].try_into().ok()?);
        let their_ephemeral: [u8; 32] = msg[8..40].try_into().ok()?;
        let enc_static = &msg[40..88];
        let enc_time = &msg[88..116];

        let mut c = hash(&[CONSTRUCTION]);
        let mut h = hash(&[&c, IDENTIFIER]);
        h = hash(&[&h, &self.public]);
        [c] = kdf::<1>(&c, &their_ephemeral);
        h = hash(&[&h, &their_ephemeral]);
        let es = self.private.diffie_hellman(&PublicKey::from(their_ephemeral));
        let [c2, k] = kdf::<2>(&c, es.as_bytes());
        c = c2;
        let their_static: [u8; 32] = open(&k, 0, enc_static, &h)?.try_into().ok()?;
        if their_static != self.peer_public {
            return None;
        }
        h = hash(&[&h, enc_static]);
        let ss = self.private.diffie_hellman(&PublicKey::from(their_static));
        let [c3, k] = kdf::<2>(&c, ss.as_bytes());
        c = c3;
        let timestamp: [u8; 12] = open(&k, 0, enc_time, &h)?.try_into().ok()?;
        if timestamp <= self.last_timestamp {
            return None;
        }
        self.last_timestamp = timestamp;
        h = hash(&[&h, enc_time]);

        // 回一个 response。
        let ephemeral = StaticSecret::random_from_rng(rand_core::OsRng);
        let ephemeral_public = PublicKey::from(&ephemeral).to_bytes();
        [c] = kdf::<1>(&c, &ephemeral_public);
        h = hash(&[&h, &ephemeral_public]);
        let ee = ephemeral.diffie_hellman(&PublicKey::from(their_ephemeral));
        [c] = kdf::<1>(&c, ee.as_bytes());
        let se = ephemeral.diffie_hellman(&PublicKey::from(their_static));
        [c] = kdf::<1>(&c, se.as_bytes());
        let [c4, tau, k] = kdf::<3>(&c, &[0u8; 32]); // 没有预共享密钥
        c = c4;
        h = hash(&[&h, &tau]);
        let empty = seal(&k, 0, &[], &h);

        let our_index = self.free_index();
        let mut out = Vec::with_capacity(92);
        out.extend_from_slice(&[2, 0, 0, 0]);
        out.extend_from_slice(&our_index.to_le_bytes());
        out.extend_from_slice(&their_index.to_le_bytes());
        out.extend_from_slice(&ephemeral_public);
        out.extend_from_slice(&empty);
        let m1 = mac1(&self.peer_mac1_key, &out);
        out.extend_from_slice(&m1);
        out.extend_from_slice(&[0u8; 16]);

        // 发起方→应答方是第一把 key，应答方→发起方是第二把。
        let [recv_key, send_key] = kdf::<2>(&c, &[]);
        self.keep(our_index, their_index, send_key, recv_key, from);
        Some(out)
    }

    fn free_index(&self) -> u32 {
        loop {
            let i = rand_index();
            let pending_clash = self.pending.as_ref().map_or(false, |p| p.our_index == i);
            if !self.sessions.contains_key(&i) && !pending_clash {
                return i;
            }
        }
    }

    /// 加一条会话，把太旧的丢掉。
    fn keep(&mut self, our_index: u32, their_index: u32, send_key: [u8; 32], recv_key: [u8; 32], peer: SocketAddr) {
        let now = Instant::now();
        self.sessions
            .retain(|_, s| now.duration_since(s.created) < Duration::from_secs(200));
        while self.sessions.len() >= 3 {
            let oldest = self
                .sessions
                .iter()
                .min_by_key(|(_, s)| s.created)
                .map(|(i, _)| *i);
            match oldest {
                Some(i) => {
                    self.sessions.remove(&i);
                }
                None => break,
            }
        }
        self.sessions.insert(
            our_index,
            Session {
                their_index,
                send_key,
                recv_key,
                send_counter: 0,
                recv_max: 0,
                recv_window: 0,
                peer,
                created: now,
            },
        );
    }

    /// 这一端发起握手：WireGuard 那边还拿着一个这边没有的旧会话时，让它尽快重建。
    fn initiate(&mut self) -> Option<Vec<u8>> {
        if self.last_initiation.map_or(false, |t| t.elapsed() < INITIATE_EVERY) {
            return None;
        }
        self.last_initiation = Some(Instant::now());
        let our_index = self.free_index();
        let ephemeral = StaticSecret::random_from_rng(rand_core::OsRng);
        let ephemeral_public = PublicKey::from(&ephemeral).to_bytes();
        let peer = PublicKey::from(self.peer_public);

        let mut c = hash(&[CONSTRUCTION]);
        let mut h = hash(&[&c, IDENTIFIER]);
        h = hash(&[&h, &self.peer_public]);
        [c] = kdf::<1>(&c, &ephemeral_public);
        h = hash(&[&h, &ephemeral_public]);
        let [c2, k] = kdf::<2>(&c, ephemeral.diffie_hellman(&peer).as_bytes());
        let enc_static = seal(&k, 0, &self.public, &h);
        h = hash(&[&h, &enc_static]);
        let [c3, k] = kdf::<2>(&c2, self.private.diffie_hellman(&peer).as_bytes());
        let enc_time = seal(&k, 0, &tai64n(), &h);
        h = hash(&[&h, &enc_time]);

        let mut out = Vec::with_capacity(148);
        out.extend_from_slice(&[1, 0, 0, 0]);
        out.extend_from_slice(&our_index.to_le_bytes());
        out.extend_from_slice(&ephemeral_public);
        out.extend_from_slice(&enc_static);
        out.extend_from_slice(&enc_time);
        let m1 = mac1(&self.peer_mac1_key, &out);
        out.extend_from_slice(&m1);
        out.extend_from_slice(&[0u8; 16]);
        self.pending = Some(Pending { our_index, ephemeral, c: c3, h });
        Some(out)
    }

    /// WireGuard 对 `initiate` 的回音。回一个空包过去，因为 WireGuard 要等
    /// 有东西真的走这条会话才会用。
    fn response(&mut self, msg: &[u8], from: SocketAddr) -> Option<Vec<u8>> {
        if mac1(&self.mac1_key, &msg[..60]) != msg[60..76] {
            return None;
        }
        let pending_ref = self.pending.as_ref()?;
        if u32::from_le_bytes(msg[8..12].try_into().ok()?) != pending_ref.our_index {
            return None;
        }
        let their_index = u32::from_le_bytes(msg[4..8].try_into().ok()?);
        let their_ephemeral: [u8; 32] = msg[12..44].try_into().ok()?;
        let theirs = PublicKey::from(their_ephemeral);

        let [c] = kdf::<1>(&pending_ref.c, &their_ephemeral);
        let mut h = hash(&[&pending_ref.h, &their_ephemeral]);
        let [c] = kdf::<1>(&c, pending_ref.ephemeral.diffie_hellman(&theirs).as_bytes());
        let [c] = kdf::<1>(&c, self.private.diffie_hellman(&theirs).as_bytes());
        let [c, tau, k] = kdf::<3>(&c, &[0u8; 32]); // 没有预共享密钥
        h = hash(&[&h, &tau]);
        open(&k, 0, &msg[44..60], &h)?;

        let our_index = pending_ref.our_index;
        self.pending = None;
        let [send_key, recv_key] = kdf::<2>(&c, &[]);
        self.keep(our_index, their_index, send_key, recv_key, from);
        self.sessions.get_mut(&our_index).map(|s| s.seal_packet(&[]))
    }

    fn transport(&mut self, msg: &[u8], from: SocketAddr) -> Option<Vec<u8>> {
        let our_index = u32::from_le_bytes(msg[4..8].try_into().ok()?);
        let counter = u64::from_le_bytes(msg[8..16].try_into().ok()?);
        if !self.sessions.contains_key(&our_index) {
            return self.initiate();
        }
        let (plain, accepted) = {
            let session = self.sessions.get_mut(&our_index)?;
            let plain = open(&session.recv_key, counter, &msg[16..], &[])?;
            let accepted = session.accept_counter(counter);
            if accepted {
                session.peer = from;
            }
            (plain, accepted)
        };
        if !accepted {
            return None;
        }
        if plain.is_empty() {
            return None; // keepalive
        }
        let mut packet = plain;
        reflect(&mut packet)?;

        // WireGuard 发送方按 16 字节对齐补零；接收方按 IP 头的总长度取。
        let padded = packet.len().div_ceil(16) * 16;
        packet.resize(padded, 0);
        let session = self.sessions.get_mut(&our_index)?;
        Some(session.seal_packet(&packet))
    }
}

/// 把 IPv4 包的源地址和目的地址对调，并裁掉 padding。其它（IPv6、坏包）丢掉。
fn reflect(packet: &mut Vec<u8>) -> Option<()> {
    if packet.len() < 20 || packet[0] >> 4 != 4 {
        return None;
    }
    let total = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total < 20 || total > packet.len() {
        return None;
    }
    packet.truncate(total);
    let (src, dst) = packet[12..20].split_at_mut(4);
    src.swap_with_slice(dst);
    Some(())
}

/// WireGuard 用的时间格式。
fn tai64n() -> [u8; 12] {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    let mut t = [0u8; 12];
    t[..8].copy_from_slice(&(0x4000_0000_0000_000a + now.as_secs()).to_be_bytes());
    t[8..].copy_from_slice(&now.subsec_nanos().to_be_bytes());
    t
}

fn rand_index() -> u32 {
    let mut b = [0u8; 4];
    rand_core::RngCore::fill_bytes(&mut rand_core::OsRng, &mut b);
    u32::from_le_bytes(b)
}

// ---------------------------------------------------------------- running it

static RUNNING: AtomicBool = AtomicBool::new(false);
/// 每次 start/stop 都加一；线程不是自己那次就退出。
static RUN: AtomicU64 = AtomicU64::new(0);
/// 最近一次反射包的时间（Unix 秒），0 表示还没收过。
static LAST_PACKET: AtomicU64 = AtomicU64::new(0);
static ERROR: Mutex<String> = Mutex::new(String::new());

/// 端口被占的时候重试的间隔。
const BIND_RETRY: Duration = Duration::from_millis(700);

fn set_error(msg: String) {
    if let Ok(mut guard) = ERROR.lock() {
        *guard = msg;
    }
}

fn bind() -> Result<UdpSocket, String> {
    match UdpSocket::bind(("127.0.0.1", PORT)) {
        Ok(socket) => {
            let _ = socket.set_read_timeout(Some(Duration::from_millis(500)));
            set_error(String::new());
            Ok(socket)
        }
        Err(e) => {
            let msg = format!("127.0.0.1:{PORT}: {e}");
            set_error(msg.clone());
            Err(msg)
        }
    }
}

/// 启动对端（幂等）。端口被别的 App 占了会返回错误。
pub fn start() -> Result<(), String> {
    if !RUNNING.swap(true, Ordering::SeqCst) {
        let run = RUN.fetch_add(1, Ordering::SeqCst) + 1;
        let spawned = std::thread::Builder::new()
            .name("fishhud-wg-loopback".into())
            .spawn(move || serve(run));
        if let Err(e) = spawned {
            stop();
            return Err(e.to_string());
        }
    }
    let err = last_error();
    if err.is_empty() {
        Ok(())
    } else {
        Err(err)
    }
}

/// 让线程退出，释放端口。
pub fn stop() {
    if RUNNING.swap(false, Ordering::SeqCst) {
        RUN.fetch_add(1, Ordering::SeqCst);
    }
}

/// 最近一次错误；运行正常时为空串。
pub fn last_error() -> String {
    ERROR.lock().map(|g| g.clone()).unwrap_or_default()
}

/// 最近一次有数据反射的时间（Unix 秒）。
pub fn last_packet_unix() -> u64 {
    LAST_PACKET.load(Ordering::Relaxed)
}

/// 一直应答，直到 stop；socket 丢了（iOS 把挂起 App 的 socket 收回）就重新绑定。
fn serve(run: u64) {
    let wanted = || RUN.load(Ordering::SeqCst) == run;
    let mut responder = Responder::new();
    let mut buf = vec![0u8; 65_536];
    let mut socket: Option<UdpSocket> = None;

    while wanted() {
        if socket.is_none() {
            match bind() {
                Ok(s) => socket = Some(s),
                Err(_) => {
                    std::thread::sleep(BIND_RETRY);
                    continue;
                }
            }
        }
        let s = match socket.as_ref() {
            Some(s) => s,
            None => continue,
        };
        match s.recv_from(&mut buf) {
            Ok((n, from)) => {
                if !from.ip().is_loopback() {
                    continue;
                }
                if let Some(reply) = responder.handle(&buf[..n], from) {
                    if reply.first() == Some(&4) && reply.len() > 32 {
                        let now = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_secs())
                            .unwrap_or(0);
                        LAST_PACKET.store(now, Ordering::Relaxed);
                    }
                    let _ = s.send_to(&reply, from);
                }
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock
                        | std::io::ErrorKind::TimedOut
                        | std::io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(e) => {
                // iOS 会把挂起 App 的 socket 收走：重新绑一次。
                set_error(format!("loopback stopped: {e}"));
                socket = None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_matches_built_in_keys() {
        let conf = config_text();
        let get = |k: &str| {
            conf.lines()
                .find_map(|l| l.strip_prefix(&format!("{k} = ")))
                .unwrap()
                .to_string()
        };
        let public = |private: &str| PublicKey::from(&StaticSecret::from(key32(private))).to_bytes();
        // 客户端配置里的 PublicKey 是这一端的公钥，PrivateKey 是客户端的私钥。
        assert_eq!(public(SERVER_PRIVATE), key32(&get("PublicKey")));
        assert_eq!(public(&get("PrivateKey")), key32(CLIENT_PUBLIC));
        assert_eq!(get("Endpoint"), format!("127.0.0.1:{PORT}"));
    }

    #[test]
    fn reflect_swaps_and_trims() {
        let mut p = vec![
            0x45, 0, 0, 20, 0, 0, 0, 0, 64, 6, 0, 0, 10, 7, 1, 1, 10, 7, 0, 1, 0, 0, 0,
        ];
        reflect(&mut p).unwrap();
        assert_eq!(p.len(), 20);
        assert_eq!(&p[12..16], &[10, 7, 0, 1]);
        assert_eq!(&p[16..20], &[10, 7, 1, 1]);
    }

    #[test]
    fn replay_window() {
        let addr: SocketAddr = "127.0.0.1:1".parse().unwrap();
        let mut s = Session {
            their_index: 0,
            send_key: [0; 32],
            recv_key: [0; 32],
            send_counter: 0,
            recv_max: 0,
            recv_window: 0,
            peer: addr,
            created: Instant::now(),
        };
        assert!(s.accept_counter(0));
        assert!(!s.accept_counter(0));
        assert!(s.accept_counter(2));
        assert!(s.accept_counter(1));
        assert!(!s.accept_counter(1));
        assert!(s.accept_counter(100));
        assert!(!s.accept_counter(30));
    }
}
