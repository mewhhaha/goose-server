"""Authenticated TLS 1.3 QUIC adapter for local Goose UDP applications."""

import argparse
import asyncio
from functools import partial
import ipaddress
import logging
from pathlib import Path
import signal
import socket
import ssl
import sys

import certifi
from qh3.asyncio import connect
from qh3.asyncio._transport import create_optimized_datagram_transport
from cryptography import x509
from cryptography.exceptions import UnsupportedAlgorithm

from credentials import MAX_CLIENTS, initialize, issue, load_clients, private_file, read_token
from relay import Gateway, Link, LOOPBACK, UDP_SIZE, configuration

MAX_GROUP = 8


def number(low, high):
    def parse(value):
        result = int(value)
        if not low <= result <= high:
            raise argparse.ArgumentTypeError(f"expected {low}..{high}")
        return result
    return parse


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    init = commands.add_parser("init", help="create a fresh 7-day loopback demo identity")
    init.add_argument("--dir", type=Path, required=True)
    init.add_argument("--clients", type=number(1, MAX_CLIENTS), default=1)
    token = commands.add_parser("issue", help="create one client credential, without overwriting")
    token.add_argument("--file", type=Path, required=True, help="new .token file")
    server = commands.add_parser("gateway", help="forward authenticated datagrams to a local game")
    server.add_argument("--listen", default=LOOPBACK, type=ipaddress.ip_address, help="literal bind IP")
    server.add_argument("--port", type=number(0, 65535), default=7443)
    server.add_argument("--game-port", type=number(1, 65535), default=7777)
    server.add_argument("--cert", type=Path, required=True, help="TLS certificate chain in PEM format")
    server.add_argument("--key", type=Path, required=True, help="private key in PEM format")
    server.add_argument("--clients", type=Path, required=True, help="directory of .token files")
    client = commands.add_parser("client", help="expose a verified gateway on 127.0.0.1")
    group = commands.add_parser("clients", help="run up to eight independent test clients together")
    for sub in (client, group):
        sub.add_argument("--host", required=True, help="gateway hostname or IP")
        sub.add_argument("--port", type=number(1, 65535), default=7443)
        sub.add_argument("--ca", type=Path, help="trust only this CA bundle (default: certifi)")
        sub.add_argument("--server-name", help="expected certificate name (default: --host)")
    client.add_argument("--local-port", type=number(0, 65535), default=7778)
    client.add_argument("--token", type=Path, required=True, help="private .token file")
    group.set_defaults(local_port=0)
    group.add_argument("--token", type=Path, required=True, action="append",
                       help="one private .token file per player, in local port order")
    return parser.parse_args()


async def gateway(args):
    config = configuration(client=False)
    private_file(args.key)
    try:
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(args.cert, args.key, password=b"")
        config.load_cert_chain(args.cert, args.key)
    except (TypeError, ValueError, UnsupportedAlgorithm) as exc:
        raise ValueError("use a certificate chain and its matching unencrypted PEM key") from exc
    service = Gateway(config, args.game_port, load_clients(args.clients))
    loop = asyncio.get_running_loop()
    # Use the same qh3 2.1.2 transport as its client. On Linux it drains a
    # burst with recvmmsg, still passing each datagram through Gateway's
    # admission checks and qh3's normal connection routing.
    family = socket.AF_INET if args.listen.version == 4 else socket.AF_INET6
    sock = socket.socket(family, socket.SOCK_DGRAM)
    try:
        sock.bind((str(args.listen), args.port))
        transport, _ = await create_optimized_datagram_transport(
            loop, lambda: service, sock=sock, gro_segment_size=UDP_SIZE
        )
    except BaseException:
        sock.close()
        raise
    reload_clients = asyncio.Event()
    loop.add_signal_handler(signal.SIGHUP, reload_clients.set)
    try:
        print("ready", transport.get_extra_info("sockname")[1], flush=True)
        while True:
            await reload_clients.wait()
            reload_clients.clear()
            try:
                tokens = await asyncio.to_thread(load_clients, args.clients, allow_empty=True)
            except (OSError, ValueError) as exc:
                print(f"reload rejected, keeping previous clients. {exc}", file=sys.stderr, flush=True)
                continue
            revoked = service.replace_tokens(tokens)
            print(f"clients={len(tokens)} revoked={revoked}", file=sys.stderr, flush=True)
    finally:
        loop.remove_signal_handler(signal.SIGHUP)
        service.close()
        print("gateway closed", dict(service.stats), file=sys.stderr)


async def client(args, token, announce):
    if not args.host.strip():
        raise ValueError("gateway host is required")
    config = configuration(client=True)
    config.server_name = args.server_name or args.host
    config.verify_mode = ssl.CERT_REQUIRED
    config.verify_hostname = True
    if args.ca:
        pem = args.ca.read_bytes()
        if not x509.load_pem_x509_certificates(pem):
            raise ValueError("empty CA bundle")
        config.load_verify_locations(cadata=pem)
    else:
        config.load_verify_locations(cafile=certifi.where())
    factory = partial(Link, local_port=args.local_port)
    # Do not send credentials or application bytes until certificate and
    # hostname verification have completed. There is no 0-RTT path.
    async with connect(args.host, args.port, configuration=config,
                       create_protocol=factory, wait_connected=True) as link:
        link._quic.send_stream_data(0, token, end_stream=True)
        link.transmit()
        await link.ready.wait()
        if link.sock is None:
            raise ValueError("admission, datagram capacity, or local bind failed")
        announce(link.sock.getsockname()[1])
        try:
            await link.wait_closed()
        finally:
            print("client closed", dict(link.stats), file=sys.stderr)
        if link.error:
            raise ValueError("gateway connection lost")


async def clients(args):
    # Share an event loop only. Each player owns distinct TLS state, a QUIC
    # connection, two UDP sockets and a private grant. Publish ports once
    # every handshake succeeds, in --token order regardless of completion.
    if len(args.token) > MAX_GROUP:
        raise ValueError(f"use at most {MAX_GROUP} tokens per process")
    tokens = [read_token(path) for path in args.token]
    if len(set(tokens)) != len(tokens):
        raise ValueError("use a distinct credential for each player")
    ports = [None] * len(tokens)

    def announce(index, port):
        ports[index] = port
        if all(ports):
            print("ready", *ports, flush=True)

    tasks = [asyncio.create_task(client(args, token, partial(announce, index)))
             for index, token in enumerate(tokens)]
    try:
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
        if not all(ports):
            raise ValueError("gateway connection lost during setup")
    finally:
        # A denied or lost link stops this test group. Drain all connections
        # concurrently to keep shutdown bounded by the single-link timeout.
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def serve(args):
    task = asyncio.current_task()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, task.cancel)
    try:
        if args.command == "client":
            await client(args, read_token(args.token), partial(print, "ready", flush=True))
        elif args.command == "clients":
            await clients(args)
        else:
            await gateway(args)
    except asyncio.CancelledError:
        pass


def main():
    args = arguments()
    logging.getLogger("quic").setLevel(logging.ERROR)
    try:
        if args.command == "init":
            initialize(args.dir, args.clients)
        elif args.command == "issue":
            issue(args.file)
        else:
            asyncio.run(serve(args))
    except ConnectionError:
        sys.exit("QUIC connection failed. Check gateway, CA and certificate name.")
    except (ValueError, OSError) as exc:
        sys.exit(f"secure transport failed. {exc}")


if __name__ == "__main__":
    main()
