# shellcheck shell=bash
# Verify a detached OpenPGP signature with OpenSSL alone, for runners without
# GnuPG: macOS ships none. It accepts only what the CLI release workflow writes:
# one v4 signature packet over a binary document, made by an RSA key with
# SHA-512. That signature signs the document followed by the packet's hashed
# fields and the v4 trailer (RFC 9580, section 5.2.4), and its value is the
# PKCS #1 v1.5 signature that `openssl dgst -verify` checks once it is
# left-padded to the key's size. As with gpgv, the pinned key is the trust
# decision and key expiry is not checked. The CLI's install.sh carries the same
# function.
#
# Usage: verify_signature_with_openssl OPENSSL KEY.pem DOCUMENT SIGNATURE.asc WORK_DIR
verify_signature_with_openssl() {
  local openssl="$1"
  local public_key="$2"
  local document="$3"
  local armored="$4"
  local work="$5"
  local -a octets
  local modulus key_bytes count ctb tag header length offset hashed_length
  local unhashed_offset mpi_offset bits signature_length trailer shift

  mkdir -p "$work" || return 1
  modulus="$("$openssl" rsa -pubin -in "$public_key" -noout -modulus 2>/dev/null)" || return 1
  modulus="${modulus#Modulus=}"
  [[ "$modulus" =~ ^[0-9A-Fa-f]+$ ]] || return 1
  key_bytes=$(( (${#modulus} + 1) / 2 ))
  # Keep the base64 body: drop the armor headers, the checksum, and the end line.
  LC_ALL=C tr -d '\r' <"$armored" | LC_ALL=C awk '
    state == 0 && $0 == "-----BEGIN PGP SIGNATURE-----" { state = 1; next }
    state == 1 && $0 ~ /^[ \t]*$/ { state = 2; next }
    state == 1 { next }
    state == 2 && $0 == "-----END PGP SIGNATURE-----" { state = 3; exit }
    state == 2 && /^=/ { next }
    state == 2 { print }
    END { if (state != 3) exit 1 }
  ' >"${work}/signature.b64" || return 1
  "$openssl" base64 -d -in "${work}/signature.b64" -out "${work}/signature.pgp" 2>/dev/null \
    || return 1
  read -r -a octets <<<"$(od -A n -v -t u1 "${work}/signature.pgp" | tr -s ' \n' '  ')" \
    || true
  count="${#octets[@]}"
  (( count >= 12 )) || return 1

  ctb="${octets[0]}"
  (( ctb & 0x80 )) || return 1
  if (( ctb & 0x40 )); then
    tag=$(( ctb & 0x3f ))
    length="${octets[1]}"
    if (( length < 192 )); then
      header=2
    elif (( length < 224 )); then
      header=3
      length=$(( (length - 192) * 256 + octets[2] + 192 ))
    elif (( length == 255 )); then
      header=6
      length=$(( octets[2] << 24 | octets[3] << 16 | octets[4] << 8 | octets[5] ))
    else
      return 1
    fi
  else
    tag=$(( ctb >> 2 & 0x0f ))
    case $(( ctb & 3 )) in
      0) header=2; length="${octets[1]}" ;;
      1) header=3; length=$(( octets[1] << 8 | octets[2] )) ;;
      2) header=5; length=$(( octets[1] << 24 | octets[2] << 16 | octets[3] << 8 | octets[4] )) ;;
      *) return 1 ;;
    esac
  fi
  # Exactly one packet: a signature, version 4, binary document, RSA, SHA-512.
  (( tag == 2 && length >= 10 && header + length == count )) || return 1
  offset="$header"
  (( octets[offset] == 4 && octets[offset + 1] == 0 )) || return 1
  (( octets[offset + 2] == 1 && octets[offset + 3] == 10 )) || return 1
  hashed_length=$(( 6 + (octets[offset + 4] << 8 | octets[offset + 5]) ))
  unhashed_offset=$(( offset + hashed_length ))
  (( unhashed_offset + 2 <= count )) || return 1
  # Skip the unhashed fields and the two-octet digest prefix.
  mpi_offset=$(( unhashed_offset + 2 + (octets[unhashed_offset] << 8 | octets[unhashed_offset + 1]) + 2 ))
  (( mpi_offset + 2 <= count )) || return 1
  bits=$(( octets[mpi_offset] << 8 | octets[mpi_offset + 1] ))
  signature_length=$(( (bits + 7) / 8 ))
  (( signature_length > 0 && signature_length <= key_bytes )) || return 1
  (( mpi_offset + 2 + signature_length == count )) || return 1

  dd if="${work}/signature.pgp" of="${work}/signed-fields" bs=1 \
    skip="$offset" count="$hashed_length" 2>/dev/null || return 1
  trailer='\0004\0377'
  for shift in 24 16 8 0; do
    trailer="${trailer}\\0$(printf '%03o' $(( hashed_length >> shift & 255 )))"
  done
  printf '%b' "$trailer" >"${work}/trailer" || return 1
  : >"${work}/signature.raw"
  if (( signature_length < key_bytes )); then
    dd if=/dev/zero of="${work}/signature.raw" bs=1 \
      count=$(( key_bytes - signature_length )) 2>/dev/null || return 1
  fi
  dd if="${work}/signature.pgp" bs=1 skip=$(( mpi_offset + 2 )) \
    count="$signature_length" 2>/dev/null >>"${work}/signature.raw" || return 1

  cat "$document" "${work}/signed-fields" "${work}/trailer" \
    | "$openssl" dgst -sha512 -verify "$public_key" -signature "${work}/signature.raw" \
      >/dev/null 2>&1
}
