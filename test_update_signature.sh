#!/bin/bash
# The Update path installs only a signed origin/main (allowed_signers). Runs swift/update.sh and
# tauri/update.sh against a throwaway origin with a stand-in install.sh, using throwaway keys only:
# a commit signed by a listed key installs; an unsigned one, one signed by another key, one that
# adds its own key to allowed_signers, and an OpenPGP one the user's own gpg calls good do not; nor
# does anything when the installed checkout has no allowed_signers. Prints ALL PASS.
set -euo pipefail
REPO=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export TMPDIR="$T"                       # update.sh's log goes here, not into the real /tmp log
ssh-keygen -q -t ed25519 -N "" -C "" -f "$T/good"; ssh-keygen -q -t ed25519 -N "" -C "" -f "$T/bad"
# A stand-in for the user's own gpg: it signs anything, and calls every signature it verifies good
# (undefined trust), as a real gpg does for any key in the keyring.
mkdir "$T/fakebin"
cat > "$T/fakebin/gpg" <<'GPG'
#!/bin/bash
mode=sign
for a in "$@"; do [ "$a" = --verify ] && mode=verify; done
if [ "$mode" = verify ]; then
  echo "[GNUPG:] NEWSIG"
  echo "[GNUPG:] GOODSIG 4AEE18F83AFDEB23 someone <someone@example.com>"
  echo "[GNUPG:] VALIDSIG 5DE3E0509C47EA3CF04A42D34AEE18F83AFDEB23 2024-01-16 1705420000 0 4 0 1 10 00 5DE3E0509C47EA3CF04A42D34AEE18F83AFDEB23"
  echo "[GNUPG:] TRUST_UNDEFINED 0 pgp"
  exit 0
fi
cat >/dev/null
echo "[GNUPG:] SIG_CREATED D 1 10 00 1705420000 5DE3E0509C47EA3CF04A42D34AEE18F83AFDEB23" >&2
printf -- '-----BEGIN PGP SIGNATURE-----\n\nwsBcBAABCAAQBQJlpmQ0CRBK7hj4Ov3rIwAAfake\n=abcd\n-----END PGP SIGNATURE-----\n'
GPG
chmod +x "$T/fakebin/gpg"
git init -q --bare "$T/origin.git"
git clone -q "$T/origin.git" "$T/work" 2>/dev/null
cd "$T/work"
git config user.email test@example.com; git config user.name test; git config gpg.format ssh; git config commit.gpgsign false
for a in swift tauri; do
  mkdir "$a"; cp "$REPO/$a/update.sh" "$a/"
  printf 'printf done > "$UPDATE_PROGRESS"\n' > "$a/install.sh"   # stand-in: no build
done
echo "test $(cut -d' ' -f1,2 "$T/good.pub")" > allowed_signers
git add -A; git commit -q -m base; git push -q origin HEAD:main
git clone -q -b main "$T/origin.git" "$T/install"
git -C "$T/install" config gpg.program "$T/fakebin/gpg"   # the user's own gpg setting
fails=0
# push <message> [signing key]: a new origin/main tip, signed when a key is given
push() {
  (cd "$T/work" && echo "$1" >> f && git add -A \
    && if [ -n "${2:-}" ]; then git -c user.signingkey="$2" commit -q -S -m "$1"; else git commit -q -m "$1"; fi \
    && git push -q origin HEAD:main)
}
# pgp_push <message>: a new tip with an OpenPGP signature the stand-in gpg made
pgp_push() {
  (cd "$T/work" && echo "$1" >> f && git add -A \
    && git -c gpg.format=openpgp -c gpg.program="$T/fakebin/gpg" commit -q -S -m "$1" \
    && git push -q origin HEAD:main)
}
# expect <app> <want: installs|refused|nosigners> <case>
expect() {
  rm -f "$T/prog"; bash "$T/install/$1/update.sh" "$T/prog" >/dev/null 2>&1 || true
  local got; got=$(cat "$T/prog" 2>/dev/null || true)
  case "$2:$got" in
    installs:done | refused:ERROR:\ origin/main\ is\ not\ signed* | nosigners:ERROR:\ no\ allowed_signers*) echo "ok   $1: $3 → $2" ;;
    *) echo "FAIL $1: $3 → wanted $2, got '$got'"; fails=$((fails + 1)) ;;
  esac
}
for app in swift tauri; do
  push "$app signed by a listed key" "$T/good"
  expect "$app" installs "signed by a listed key"
  push "$app unsigned"
  expect "$app" refused "unsigned"
  push "$app signed by another key" "$T/bad"
  expect "$app" refused "signed by another key"
  (cd "$T/work" && echo "test $(cut -d' ' -f1,2 "$T/bad.pub")" >> allowed_signers)
  push "$app adds its own key" "$T/bad"
  expect "$app" refused "adds its own key to allowed_signers"
  (cd "$T/work" && git checkout -q HEAD~1 -- allowed_signers)
  pgp_push "$app signed with OpenPGP"
  expect "$app" refused "OpenPGP signature the user's gpg calls good"
  push "$app signed, checkout without allowed_signers" "$T/good"
  rm "$T/install/allowed_signers"
  expect "$app" nosigners "installed checkout has no allowed_signers"
  git -C "$T/install" checkout -q -- allowed_signers
  # back to a good tip for the next app
  push "$app signed again" "$T/good"
  expect "$app" installs "signed by a listed key, after the refusals"
done
[ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
