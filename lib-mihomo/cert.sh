#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 每个 SNI 一个目录，便于换域名后保留旧证书。
cert_safe_name() {
  printf '%s' "${1:-default}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9.*-]+/_/g'
}

cert_dir_for() {
  printf '%s/%s' "${CERT_DIR}" "$(cert_safe_name "$1")"
}

cert_file() {
  printf '%s/fullchain.pem' "$(cert_dir_for "$1")"
}

key_file() {
  printf '%s/privkey.pem' "$(cert_dir_for "$1")"
}

cert_exists() {
  [ -s "$(cert_file "$1")" ] && [ -s "$(key_file "$1")" ]
}

# 自签证书：EC P-256 + SAN=DNS:<sni>，10 年有效。
# 客户端需要 skip-cert-verify / insecure，脚本生成的分享链接已带 insecure=1。
cert_generate_selfsigned() {
  local sni="${1:?sni required}" dir c k
  dir="$(cert_dir_for "${sni}")"
  c="$(cert_file "${sni}")"
  k="$(key_file "${sni}")"
  mkdir -p "${dir}"
  chmod 700 "${dir}"
  if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -days 3650 -nodes -keyout "${k}" -out "${c}" \
    -subj "/CN=${sni}" -addext "subjectAltName=DNS:${sni}" >/dev/null 2>&1; then
    print_err "生成自签证书失败（openssl）。"
    return 1
  fi
  chmod 600 "${c}" "${k}"
  return 0
}

cert_ensure() {
  local sni="${1:?sni required}"
  cert_exists "${sni}" && return 0
  print_info "为 ${sni} 生成自签证书..."
  cert_generate_selfsigned "${sni}"
}

# 用自有证书覆盖（网页可以粘贴 PEM 内容）。
cert_install_text() {
  local sni="$1" cert_src="$2" key_src="$3" dir c k
  dir="$(cert_dir_for "${sni}")"
  c="$(cert_file "${sni}")"
  k="$(key_file "${sni}")"
  mkdir -p "${dir}"
  chmod 700 "${dir}"
  cp "${cert_src}" "${c}" && cp "${key_src}" "${k}" && chmod 600 "${c}" "${k}"
  if ! openssl x509 -in "${c}" -noout >/dev/null 2>&1; then
    print_err "证书内容不是有效的 PEM。"
    return 1
  fi
  return 0
}

cert_fingerprint() {
  local sni="$1"
  cert_exists "${sni}" || return 1
  openssl x509 -in "$(cert_file "${sni}")" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}

cert_expiry() {
  local sni="$1"
  cert_exists "${sni}" || return 1
  openssl x509 -in "$(cert_file "${sni}")" -noout -enddate 2>/dev/null | sed 's/^notAfter=//'
}

cert_list() {
  local d
  [ -d "${CERT_DIR}" ] || return 0
  for d in "${CERT_DIR}"/*/; do
    [ -d "${d}" ] || continue
    printf '%s\n' "$(basename "${d}")"
  done
}

# reality 密钥对：X25519，私钥/公钥都是 base64url 无 padding（mihomo 只认这个格式）。
reality_keypair() {
  local tmpdir priv pub
  tmpdir="$(mktemp -d "${RUNTIME_DIR:-/tmp}/reality.XXXXXX")"
  if ! openssl genpkey -algorithm X25519 -out "${tmpdir}/k.pem" >/dev/null 2>&1; then
    rm -rf "${tmpdir}"
    return 1
  fi
  priv="$(openssl pkey -in "${tmpdir}/k.pem" -outform DER 2>/dev/null | tail -c 32 | base64 | tr -d '=' | tr '/+' '_-')"
  pub="$(openssl pkey -in "${tmpdir}/k.pem" -pubout -outform DER 2>/dev/null | tail -c 32 | base64 | tr -d '=' | tr '/+' '_-')"
  rm -rf "${tmpdir}"
  [ -n "${priv}" ] && [ -n "${pub}" ] || return 1
  printf '%s\n%s\n' "${priv}" "${pub}"
}

reality_short_id() {
  openssl rand -hex 4
}
