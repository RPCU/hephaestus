# shellcheck shell=bash
# First-boot setup of the lone Garage node, safe to run again at every start:
# layout, bucket, size cap and access key. Expects BUCKET, CAPACITY, MAX_SIZE.
for _ in $(seq 60); do
  garage status >/dev/null 2>&1 && break
  sleep 1
done

node="$(garage node id -q | cut -d@ -f1)"
if garage status | grep -q 'NO ROLE ASSIGNED'; then
  garage layout assign -z sunraku -c "$CAPACITY" "$node"
  garage layout apply --version 1
fi

# The layout takes a moment to settle; bucket calls fail until it has.
for _ in $(seq 30); do
  garage bucket list >/dev/null 2>&1 && break
  sleep 1
done

garage bucket info "$BUCKET" >/dev/null 2>&1 || garage bucket create "$BUCKET"
garage bucket set-quotas --max-size "$MAX_SIZE" "$BUCKET"
# Output dropped: `key create` prints the secret, which must not reach the journal.
garage key info "$BUCKET" >/dev/null 2>&1 || garage key create "$BUCKET" >/dev/null
garage bucket allow --read --write "$BUCKET" --key "$BUCKET" >/dev/null
