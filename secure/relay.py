"""One authenticated QUIC connection owns one private, nonblocking UDP socket."""

import asyncio
from collections import Counter
from functools import partial
import secrets
import socket
import time

from aioquic.asyncio import QuicConnectionProtocol
from aioquic.asyncio.server import QuicServer
from aioquic.buffer import Buffer
from aioquic.quic import events
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.packet import QuicPacketType, pull_quic_header

from credentials import TOKEN_BYTES


ALPN = "goose-datagram-v1"
LOOPBACK = "127.0.0.1"
MTU = 1200
AUTH_TIMEOUT = 8
MAX_PENDING = 32
MAX_QUEUED = 8
ACCEPTED = b"\x01"


def configuration(client: bool) -> QuicConfiguration:
    # Allow for a 20-byte connection ID, short header, packet number, AEAD
    # tag and DATAGRAM framing. Both endpoints wait for path MTU discovery.
    return QuicConfiguration(
        is_client=client, alpn_protocols=[ALPN], idle_timeout=60,
        max_datagram_size=MTU + 42, max_datagram_frame_size=MTU + 3,
        max_data=1024, max_stream_data=128, migrate_to_preferred_address=False,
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
        # Bound work before aioquic allocates a connection. Known IDs must
        # still pass during a full handshake backlog. aioquic 1.10.0 keeps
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
        self.peer = None
        self.identity = None
        self.last_local = 0.0
        self.inbound = Budget(512)
        self.outbound = Budget(512)
        self.loop = asyncio.get_running_loop()
        self.timeout = self.loop.call_later(AUTH_TIMEOUT, self.close, 1, "setup timeout")
        self.error = 0
        if gateway is not None:
            gateway.links.add(self)
            self.stats = gateway.stats
        else:
            self.stats = Counter()

    async def wait_connected(self):
        # A SIGTERM during setup can cancel this wait. An event avoids
        # leaving aioquic's shielded connection future without a consumer.
        await self.handshake.wait()
        if not self.verified or self.quic_connection.is_closing():
            raise ConnectionError

    def release(self):
        self.timeout.cancel()
        if self.sock is not None:
            self.loop.remove_reader(self.sock.fileno())
            self.sock.close()
            self.sock = None
        if self.gateway is not None and self.authenticated:
            self.gateway.busy.remove(bytes(self.control))
        self.verified = self.authenticated = False
        self.control.clear()
        self.handshake.set()
        self.ready.set()

    def close(self, error_code=0, reason_phrase=""):
        self.release()
        super().close(error_code=error_code, reason_phrase=reason_phrase)

    def quic_event_received(self, event):
        if isinstance(event, events.ConnectionTerminated):
            self.error = event.error_code
            self.release()
            if self.gateway is not None:
                self.gateway.links.discard(self)
        elif self.quic_connection.is_closing():
            return
        elif isinstance(event, events.HandshakeCompleted):
            if (event.alpn_protocol != ALPN or event.early_data_accepted or event.session_resumed
                    or (self.gateway is None and not event.peer_certificates)):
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
        quic = self.quic_connection
        if quic.is_closing():
            # Release the credential now, without waiting for QUIC's drain
            # interval. Keep the link counted until ConnectionTerminated.
            self.release()
            return
        # Acknowledging a path probe can raise the frame capacity without
        # generating a separate application event.
        if (self.authenticated and self.sock is None
                and (quic.get_datagram_frame_capacity() or 0) >= MTU):
            try:
                self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                self.sock.setblocking(False)
                if self.gateway is not None:
                    self.sock.connect((LOOPBACK, self.gateway.game_port))
                else:
                    self.sock.bind((LOOPBACK, self.local_port))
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
        if self.sock is None or self.quic_connection.is_closing():
            return
        try:
            # One extra byte detects oversize datagrams. Never forward a prefix.
            data, peer = self.sock.recvfrom(MTU + 1)
        except OSError:
            self.stats["dropped"] += 1
            return
        if not data or len(data) > MTU or not self.outbound.take():
            self.stats["dropped"] += 1
            return
        if self.gateway is None:
            now = self.loop.time()
            if peer != self.peer:
                # A restarted game often gets a new ephemeral port. Pin one
                # peer until BYE, or accept a fresh HELLO after silence.
                hello = (len(data) == 32 and data[:24] == b"GS\x01\x01" + bytes(20)
                         and data[24:] != bytes(8))
                if self.peer is not None and not (hello and now - self.last_local >= 2):
                    self.stats["dropped"] += 1
                    return
                self.peer, self.identity = peer, None
            self.last_local = now
        quic = self.quic_connection
        # PMTU can change during migration. A lost packet is preferable to
        # unreliable traffic blocking behind old input. aioquic 1.10.0 has
        # no public pending DATAGRAM count, so keep this bound under test.
        if (len(data) > (quic.get_datagram_frame_capacity() or 0)
                or len(quic._datagrams_pending) >= MAX_QUEUED):
            self.stats["dropped"] += 1
            return
        quic.send_datagram_frame(data)
        self.transmit()
        self.stats["sent"] += 1
        self.unpin_on_bye(data)

    def to_game(self, data):
        if (not data or len(data) > MTU or not self.inbound.take()
                or (self.gateway is None and self.peer is None)):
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
            self.peer, self.identity = None, None
