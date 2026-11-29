#!/bin/zsh
# 生成一个本地自签的代码签名证书 "Hearth Local Signing" 并导入登录钥匙串。
# build.sh 会自动使用它。用固定证书签名后，重新编译不会让系统权限（本地网络、通知）失效。
# 证书只在本机使用，不需要（也不会）被系统信任。
set -euo pipefail
NAME="Hearth Local Signing"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then
  echo "已存在：$NAME"; exit 0
fi
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
cat > "$W/cs.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/key.pem" -out "$W/cert.pem" -days 3650 -config "$W/cs.cnf" 2>/dev/null
PASS=$(openssl rand -hex 12)
openssl pkcs12 -export -out "$W/id.p12" -inkey "$W/key.pem" -in "$W/cert.pem" -passout "pass:$PASS" -name "$NAME"
security import "$W/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PASS" -T /usr/bin/codesign
echo "已创建：$NAME"
