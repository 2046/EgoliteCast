#!/bin/zsh
# 创建一个稳定的自签代码签名身份。
# ad-hoc 签名每次重编 cdhash 都变，屏幕录制授权会掉；用固定证书就不会。
set -e
CN="EgoliteCast Dev"

if security find-identity -p codesigning 2>/dev/null | grep -q "$CN"; then
  echo "已存在: $CN"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

openssl req -x509 -newkey rsa:2048 -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
  -days 3650 -nodes -subj "/CN=$CN/O=EgoliteCast" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1

# macOS 的 security import 不认 OpenSSL 3+ 的默认 PKCS#12 加密
openssl pkcs12 -export -legacy -out "$tmp/id.p12" -inkey "$tmp/key.pem" \
  -in "$tmp/cert.pem" -passout pass:egolite >/dev/null 2>&1

security import "$tmp/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P egolite -T /usr/bin/codesign -T /usr/bin/security >/dev/null

echo "已创建签名身份: $CN"
