"""One authenticated QUIC connection owns one private, nonblocking UDP socket."""

import asyncio
from collections import Counter, deque
from functools import partial
import secrets
import socket
import time

from qh3._hazmat import UdpSocketState
from qh3.asyncio import QuicConnectionProtocol
from qh3.asyncio.server import QuicServer
from qh3.quic import events
from qh3.quic.configuration import QuicConfiguration
from qh3.quic.connection import QuicConnectionError
from qh3.quic.packet import Buffer, QuicPacketType, pull_quic_header

from credentials import TOKEN_BYTES


ALPN = "goose-datagram-v1"
LOOPBACK = "127.0.0.1"
MTU = 1200
AUTH_TIMEOUT = 8
MAX_PENDING = 32
MAX_QUEUED = 8
MAX_OUTSTANDING = 128
MARK_EVERY = 4
MAX_PROBES = 8
UDP_SIZE = MTU + 42
ACCEPTED = b"\x01"


def configuration(client: bool) -> QuicConfiguration:
    # Allow for a 20-byte connection ID, short header, packet number, AEAD
    # tag and DATAGRAM framing. The tunnel needs this fixed path capacity.
    return QuicConfiguration(
        is_client=client, alpn_protocols=[ALPN], idle_timeout=60,
        max_datagram_size=UDP_SIZE, max_datagram_frame_size=MTU + 3,
        max_data=1024, max_stream_data=128, probe_datagram_size=False,
    )


class Budget:
    """One quarter second of burst credit. No queue of delayed inputs."""

    def __init__(self, rate):
        self.rate = rate
        self.credit = rate / 4
        self.last = time.monotonic()

    def take(self):
        now = time.monotonic()
        self.credit = min(self.rate / 4, self.credit + self.rate * (now - self.last))
        self.last = now
        if self.credit < 1:
            return False
        self.credit -= 1
        return True


class Gateway(QuicServer):
    def __init__(self, config, game_port, tokens):
        self.game_port = game_port
        self.tokens = tokens
        self.busy = set()
        self.links = set()
        self.initials = Budget(256)
        self.stats = Counter()
        super().__init__(configuration=config, retry=True,
                         create_protocol=partial(Link, gateway=self))

    def datagram_received(self, data, addr):
        # Bound work before qh3 allocates a connection. Known IDs must
        # still pass during a full handshake backlog. qh3 2.1.2 keeps
        # its ID table in _protocols and has no admission hook.
        if data and data[0] & 0x80:
            try:
                header = pull_quic_header(Buffer(data=data), host_cid_length=8)
            except ValueError:
                return
            if (header.packet_type == QuicPacketType.INITIAL
                    and header.destination_cid not in self._protocols
                    and (len(self.links) - len(self.busy) >= MAX_PENDING
                         or not self.initials.take())):
                self.stats["limited"] += 1
                return
        super().datagram_received(data, addr)

    def reserve(self, token):
        if not any(secrets.compare_digest(token, known) for known in self.tokens):
            return False
        if token in self.busy:
            return False
        self.busy.add(token)
        return True

    def replace_tokens(self, tokens):
        # Publish one validated set and release removed grants without
        # yielding. A concurrent admission always sees a complete set.
        self.tokens = tokens
        revoked = 0
        for link in list(self.links):
            if link.authenticated and bytes(link.control) not in tokens:
                link.close(1, "authorization revoked")
                revoked += 1
        self.stats["revoked"] += revoked
        return revoked


class Link(QuicConnectionProtocol):
    def __init__(self, *args, gateway=None, local_port=0, **kwargs):
        super().__init__(*args, **kwargs)
        self.gateway = gateway
        self.local_port = local_port
        self.ready = asyncio.Event()
        self.handshake = asyncio.Event()
        self.verified = False
        self.authenticated = False
        self.control = bytearray()
        self.sock = None
        self.receiver = None
        self.peer = None
        self.identity = None
        self.nonce = None
        self.join_token = None
        self.last_local = 0.0
        self.inbound = Budget(512)
        self.outbound = Budget(512)
        self.loop = asyncio.get_running_loop()
        self.timeout = self.loop.call_later(AUTH_TIMEOUT, self.close, 1, "setup timeout")
        self.error = 0
        self.submitted = self.acked = 0
        self.stalls = deque()
        self.next_probe = 0.0
        self.probes = 0
        self.shutting_down = False
        if gateway is not None:
            gateway.links.add(self)
            self.stats = gateway.stats
        else:
            self.stats = Counter()

    async def wait_connected(self):
        # A SIGTERM during setup can cancel this wait. An event avoids
        # leaving qh3's shielded connection future without a consumer.
        await self.handshake.wait()
        if not self.verified or self.closing():
            raise ConnectionError

    def release(self):
        self.timeout.cancel()
        if self.sock is not None:
            self.loop.remove_reader(self.sock.fileno())
            self.receiver = None
            self.sock.close()
            self.sock = None
        if self.gateway is not None and self.authenticated:
            self.gateway.busy.remove(bytes(self.control))
        self.verified = self.authenticated = False
        self.control.clear()
        self.handshake.set()
        self.ready.set()

    async def wait_closed(self):
        # The client context drains on exit. A high loss estimate can push
        # transport drain time past the process shutdown budget. Release the
        # game socket first, then bound only this final client-side wait.
        if not self.shutting_down:
            return await super().wait_closed()
        try:
            async with asyncio.timeout(1):
                await super().wait_closed()
        except TimeoutError:
            if self._timer is not None:
                self._timer.cancel()

    def close(self, error_code=0, reason_phrase=""):
        self.shutting_down = True
        self.release()
        self._quic.close(error_code=error_code, reason_phrase=reason_phrase)
        self.transmit()

    def closing(self):
        return self._quic._close_event is not None or (
            self._quic._core is not None and
            self._quic._core.state in ("closing", "draining", "terminated")
        )

    def quic_event_received(self, event):
        if isinstance(event, events.ConnectionTerminated):
            self.error = event.error_code
            self.release()
            if self.gateway is not None:
                self.gateway.links.discard(self)
        elif self.closing():
            return
        elif isinstance(event, events.HandshakeCompleted):
            if (event.alpn_protocol != ALPN or event.early_data_accepted or event.session_resumed
                    or (self.gateway is None and self._quic.get_peercert() is None)):
                self.close(1, "invalid handshake")
                return
            self.verified = True
            self.handshake.set()
        elif isinstance(event, events.StreamDataReceived):
            if not self.control_frame(event):
                self.stats["denied"] += 1
                self.close(1, "admission failed")
        elif isinstance(event, (events.StreamReset, events.StopSendingReceived)):
            self.close(1, "admission interrupted")
        elif isinstance(event, events.PingAcknowledged):
            if self.acked < event.uid <= self.submitted:
                self.acked = event.uid
                self.probes = 0
                while self.stalls and self.stalls[0] <= self.acked:
                    self.stalls.popleft()
        elif isinstance(event, events.DatagramFrameReceived):
            if self.sock is None:
                self.close(1, "admission required")
            else:
                self.to_game(event.data)

    def control_frame(self, event):
        # The only stream is client-initiated bidirectional stream 0.
        # Its two FINs delimit one credential and one positive response.
        size = TOKEN_BYTES if self.gateway is not None else len(ACCEPTED)
        if (not self.verified or self.authenticated or event.stream_id != 0
                or len(self.control) + len(event.data) > size):
            return False
        self.control.extend(event.data)
        if not event.end_stream:
            return True
        if len(self.control) != size:
            return False
        if self.gateway is not None:
            self.authenticated = self.gateway.reserve(bytes(self.control))
        else:
            self.authenticated = self.control == ACCEPTED
        return self.authenticated

    def datagram_received(self, data, addr):
        super().datagram_received(data, addr)
        self.check_ready()

    def datagrams_received(self, data, addr):
        super().datagrams_received(data, addr)
        self.check_ready()

    def check_ready(self):
        quic = self._quic
        if self.closing():
            # Release the credential now, without waiting for QUIC's drain
            # interval. Keep the link counted until ConnectionTerminated.
            self.release()
            return
        if self.authenticated and self.sock is None:
            # The transport uses a fixed payload budget. Do not enqueue a
            # game frame that cannot fit the negotiated parameters.
            params = quic._tls.remote_transport_parameters
            if (params is None
                    or (params.max_datagram_frame_size or 0) < MTU + 3
                    or (params.max_udp_payload_size or 65527) < UDP_SIZE
                    or quic._core.active_path[5] < UDP_SIZE):
                self.close(1, "insufficient datagram capacity")
                return
            try:
                self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                self.sock.setblocking(False)
                if self.gateway is not None:
                    self.sock.connect((LOOPBACK, self.gateway.game_port))
                else:
                    self.sock.bind((LOOPBACK, self.local_port))
                try:
                    self.receiver = UdpSocketState(self.sock.fileno())
                except (OSError, NotImplementedError):
                    self.receiver = None
                self.loop.add_reader(self.sock.fileno(), self.from_game)
            except OSError:
                self.close(1, "local socket unavailable")
                return
            self.timeout.cancel()
            if self.gateway is not None:
                quic.send_stream_data(0, ACCEPTED, end_stream=True)
                self.transmit()
            self.stats["admitted"] += 1
            self.ready.set()

    def from_game(self):
        if self.sock is None or self.closing():
            return
        try:
            # A single recvmmsg returns the packets already queued for this
            # peer. Never sleep to batch. Keep the one-byte oversize check
            # on platforms without native UDP receive support.
            if self.receiver is not None:
                packets = self.receiver.recv()
            else:
                packets = [self.sock.recvfrom(MTU + 1)]
        except BlockingIOError:
            return
        except OSError:
            self.stats["dropped"] += 1
            return
        try:
            pending = []
            for data, peer in packets:
                # Coalesce only game UPDATEs already in this read. Flush
                # before a control packet could replace the pinned peer.
                batch = len(packets) > 1 and data[:4] == b"GS\x01\x06"
                if pending and not batch:
                    self.flush_game(pending)
                if self.sock is None:
                    return  # A previous send closed this link.
                if not self.admit_packet(data, peer):
                    self.stats["dropped"] += 1
                elif batch:
                    pending.append(data)
                    if len(pending) == MARK_EVERY:
                        self.flush_game(pending)
                elif self.forward(data):
                    self.stats["sent"] += 1
                    self.unpin_on_bye(data)
                else:
                    self.stats["dropped"] += 1
            if pending:
                self.flush_game(pending)
        except (ValueError, QuicConnectionError):
            self.stats["dropped"] += 1
            self.close(1, "transport unavailable")

    def admit_packet(self, data, peer):
        if not data or len(data) > MTU or not self.outbound.take():
            return False
        if self.gateway is None:
            now = self.loop.time()
            hello = (len(data) == 32 and data[:24] == b"GS\x01\x01" + bytes(20)
                     and data[24:] != bytes(8))
            if peer != self.peer:
                # A restarted game often gets a new ephemeral port. Pin one
                # peer until BYE, or accept a fresh HELLO after silence.
                if self.peer is not None and not (hello and now - self.last_local >= 2):
                    return False
                self.peer = peer
                self.nonce = self.join_token = self.identity = None
            if hello and data[24:] != self.nonce:
                # A relay can keep the same UDP source on reconnection.
                self.nonce = data[24:]
                self.join_token = self.identity = None
            elif (len(data) >= 32 and data[:4] == b"GS\x01\x03"
                  and data[24:32] == self.nonce and self.identity is None):
                self.join_token = data[8:24]
            self.last_local = now
        return True

    def flush_game(self, pending):
        while pending:
            count = self.forward(*pending)
            if not count:
                self.stats["dropped"] += len(pending)
                pending.clear()
                return
            self.stats["sent"] += count
            self.stats["batched"] += count - 1
            del pending[:count]

    def forward(self, data, *more):
        """Return the number of frames submitted, stopping at a PING marker."""
        # qh3 queues DATAGRAMs separately from streams. Reserve enough
        # congestion credit for one full QUIC packet per frame, even when
        # small frames could share a packet. Stop at a cumulative marker.
        quic = self._quic
        core = quic._core
        path = core.active_path
        if path[5] < UDP_SIZE:
            return 0
        credit = (core.congestion_window - core.bytes_in_flight) // UDP_SIZE
        if self._transport is not None:
            buffered = self._transport.get_write_buffer_size()
            credit = min(credit, (MAX_QUEUED * UDP_SIZE - buffered) // UDP_SIZE)
        if credit <= 0:
            return 0
        credit = min(credit, MAX_OUTSTANDING - (self.submitted - self.acked),
                     MAX_QUEUED - len(self.stalls))
        if credit <= 0:
            # Lost PINGs need not be retransmitted by QUIC. Bound our own
            # marker retries and allow a recovered path to return credit.
            now = self.loop.time()
            if now >= self.next_probe:
                if self.probes == MAX_PROBES:
                    self.close(1, "transport stalled")
                    return 0
                self.next_probe = now + 1
                self.probes += 1
                quic.send_ping(self.submitted)
                self.transmit()
            return 0
        count = min(1 + len(more), credit, MARK_EVERY - self.submitted % MARK_EVERY)
        quic.send_datagram_frame(data)
        total = len(data)
        for frame in more[:count - 1]:
            quic.send_datagram_frame(frame)
            total += len(frame)
        self.submitted += count
        # qh3 2.1.2 enqueues PING behind DATAGRAMs in the same FIFO.
        # An ACK for this marker proves earlier frames left the queue.
        # It says nothing about whether game data reached the recipient.
        marked = self.submitted % MARK_EVERY == 0
        if marked:
            quic.send_ping(self.submitted)
        self.transmit()
        if core.active_path[3] < path[3] + total:
            self.stalls.extend(range(self.submitted - count + 1, self.submitted + 1))
            if not marked:
                quic.send_ping(self.submitted)
                self.transmit()
        return count

    def current_reply(self, data):
        # A previous game's UPDATE, PING or WELCOME may still be in flight
        # when this tunnel binds a new peer. Match the handshake first.
        if data[:3] != b"GS\x01":
            return self.nonce is None
        if len(data) < 32 or self.nonce is None:
            return False
        if self.identity is not None:
            return data[4:24] == self.identity
        if data[3] == 2:  # CHALLENGE
            return len(data) == 32 and data[24:] == self.nonce
        # WELCOME or REFUSE must answer this client's own JOIN.
        return len(data) == 32 and data[3] in (4, 5) and data[8:24] == self.join_token

    def to_game(self, data):
        if (not data or len(data) > MTU or not self.inbound.take()
                or (self.gateway is None and (self.peer is None or not self.current_reply(data)))):
            self.stats["dropped"] += 1
            return
        try:
            if self.gateway is not None:
                self.sock.send(data)
            else:
                self.sock.sendto(data, self.peer)
                if len(data) == 32 and data[:4] == b"GS\x01\x04":  # WELCOME
                    self.identity = data[4:24]
                self.unpin_on_bye(data)
            self.stats["received"] += 1
        except OSError:
            self.stats["dropped"] += 1

    def unpin_on_bye(self, data):
        if len(data) == 32 and data[:4] == b"GS\x01\x0b" and data[4:24] == self.identity:
            self.peer = self.nonce = self.join_token = self.identity = None
