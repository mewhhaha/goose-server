"""Generate loopback-only demo certificates and read per-client secrets."""

import datetime as dt
import ipaddress
import os
from pathlib import Path
import secrets
import stat

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID


MAX_CLIENTS = 256
TOKEN_BYTES = 32


def private_file(path: Path):
    info = path.stat()
    if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
        raise ValueError(f"{path} must be a regular, owner-only file (chmod 600)")
    return info


def read_token(path: Path) -> bytes:
    if private_file(path).st_size == TOKEN_BYTES:
        data = path.read_bytes()
        if len(data) == TOKEN_BYTES and any(data):
            return data
    raise ValueError(f"{path} must contain a random 32-byte credential")


def load_clients(directory: Path, *, allow_empty=False) -> set[bytes]:
    tokens = set()
    # iterdir propagates read errors. A failed scan must be distinguishable
    # from an intentionally empty directory when revoking all clients.
    for path in directory.iterdir():
        if path.suffix != ".token":
            continue
        token = read_token(path)
        if token in tokens:
            raise ValueError(f"duplicate credential in {directory}")
        if len(tokens) == MAX_CLIENTS:
            raise ValueError(f"at most {MAX_CLIENTS} clients per gateway")
        tokens.add(token)
    if not tokens and not allow_empty:
        raise ValueError(f"no *.token credentials in {directory}")
    return tokens


def write_private(path: Path, data: bytes):
    # Exclusive creation prevents accidental replacement during key rotation.
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as file:
        file.write(data)


def issue(path: Path):
    if path.suffix != ".token":
        raise ValueError("use a filename ending in .token")
    write_private(path, secrets.token_bytes(TOKEN_BYTES))


def initialize(directory: Path, count: int):
    """Create short-lived test material. The CA private key never goes to disk."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    (directory / ".gitignore").write_text("*\n")
    clients = directory / "clients"
    clients.mkdir(mode=0o700)
    for i in range(1, count + 1):
        issue(clients / f"{i}.token")

    now = dt.datetime.now(dt.timezone.utc)
    ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Goose local demo CA")])
    ca_key = ec.generate_private_key(ec.SECP256R1())
    key = ec.generate_private_key(ec.SECP256R1())
    base = (x509.CertificateBuilder()
            .issuer_name(ca_name)
            .not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(now + dt.timedelta(days=7)))
    ca = (base.subject_name(ca_name)
          .serial_number(x509.random_serial_number())
          .public_key(ca_key.public_key())
          .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
          .sign(ca_key, hashes.SHA256()))
    names = [x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1")),
             x509.IPAddress(ipaddress.ip_address("::1"))]
    cert = (base.subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")]))
            .serial_number(x509.random_serial_number())
            .public_key(key.public_key())
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.SubjectAlternativeName(names), critical=False)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .sign(ca_key, hashes.SHA256()))
    (directory / "ca.pem").write_bytes(ca.public_bytes(serialization.Encoding.PEM))
    (directory / "server.pem").write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    write_private(directory / "server.key", key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()
    ))
