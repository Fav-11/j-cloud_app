"""One-off generator for relay TLS test fixtures (valid + expired certs)."""
from pathlib import Path
from datetime import datetime, timedelta, timezone
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

out = Path(__file__).resolve().parent / "test" / "fixtures"
out.mkdir(parents=True, exist_ok=True)

key = ec.generate_private_key(ec.SECP256R1())
name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "relay.test.local")])
now = datetime.now(timezone.utc)


def make(not_before, not_after):
    return (x509.CertificateBuilder()
            .subject_name(name).issuer_name(name)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(not_before).not_valid_after(not_after)
            .add_extension(
                x509.SubjectAlternativeName([x509.DNSName("relay.test.local")]),
                critical=False)
            .sign(key, hashes.SHA256()))


valid = make(now - timedelta(days=1), now + timedelta(days=3650))
expired = make(now - timedelta(days=30), now - timedelta(days=1))

(out / "relay_cert_valid.pem").write_bytes(
    valid.public_bytes(serialization.Encoding.PEM))
(out / "relay_cert_expired.pem").write_bytes(
    expired.public_bytes(serialization.Encoding.PEM))
(out / "relay_key.pem").write_bytes(key.private_bytes(
    serialization.Encoding.PEM,
    serialization.PrivateFormat.TraditionalOpenSSL,
    serialization.NoEncryption()))

import hashlib  # noqa: E402
for label, cert in (("VALID", valid), ("EXPIRED", expired)):
    der = cert.public_bytes(serialization.Encoding.DER)
    print(label, hashlib.sha256(der).hexdigest())
print("fixtures written to", out)
