#!/usr/bin/env bash
#
# Export the public root certificate to hand to BYOD devices.
# Only the certificate leaves the cluster — the CA private key stays in the
# cert-manager Secret and is never exported.
set -euo pipefail

out="${1:-conal-test-ca.crt}"

kubectl get secret conal-test-ca -n cert-manager \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > "${out}"

echo "▸ Wrote ${out}"
openssl x509 -in "${out}" -noout -subject -issuer -dates -fingerprint -sha256

cat <<EOF

Send this file to the client over a channel they can trust, and read them the
SHA-256 fingerprint above out of band. Installing a root CA is exactly the kind
of thing a careful person should refuse to do on a fingerprint they were sent in
the same email as the file.
EOF
