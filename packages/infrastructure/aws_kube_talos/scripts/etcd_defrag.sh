# shellcheck shell=sh
set -eu

# NOTE: talosctl needs explicit nodes; the in-cluster talosconfig only names the talos.default endpoint.
for ip in $CONTROLLER_IPS; do
  # NOTE: talosctl prints humanized SI sizes plus the in-use percentage as "(NN.NN%)"
  # shellcheck disable=SC2046
  set -- $(talosctl -n "$ip" etcd status | awk '
    NR == 2 {
      for (i = 1; i <= NF; i++) if ($i ~ /%\)$/) {
        pct = $i; gsub(/[()%]/, "", pct)
        u = $(i - 3)
        m = (u == "kB") ? 1e3 : (u == "MB") ? 1e6 : (u == "GB") ? 1e9 : (u == "TB") ? 1e12 : 1
        printf "%.0f %s\n", $(i - 4) * m, pct
      }
    }')
  [ $# -eq 2 ] || {
    echo "$ip: cannot parse etcd status" >&2
    exit 1
  }
  size=$1
  pct=$2

  needed=$(awk -v size="$size" -v pct="$pct" -v quota="$QUOTA_BYTES" -v min="$MIN_DB_PERCENT" -v max="$MAX_IN_USE_PERCENT" \
    'BEGIN { print (size * 100 > quota * min && pct < max) ? "true" : "false" }')
  echo "$ip: db_bytes=$size in_use_percent=$pct quota_bytes=$QUOTA_BYTES defrag_needed=$needed"
  [ "$needed" = true ] || continue
  [ "$DRY_RUN" != true ] || {
    echo "$ip: DRY_RUN set, skipping defrag"
    continue
  }

  talosctl -n "$ip" etcd defrag
  if talosctl -n "$ip" etcd alarm list | grep -q NOSPACE; then
    talosctl -n "$ip" etcd alarm disarm
  fi
done
