#!/bin/sh
set -eu

CADDY_ETC=/var/data/caddy/etc
EXPORT=/var/data/existdb/export
LINK=$CADDY_ETC/caddy_config.prod.json
SPLICE=$CADDY_ETC/splice.jq
COMBINE=$CADDY_ETC/combine.jq
COMBINED=$CADDY_ETC/combined_routes.json

# 1. jq filters — persist them next to the config so they survive container restarts
sudo -u sal sh -c "cat > $SPLICE" <<'JQ'
walk(
  if type == "object" and .["@id"]? == "routing_map"
  then .mappings = $routes[0]
  else . end
)
JQ

sudo -u sal sh -c "cat > $COMBINE" <<'JQ'
[.[] | (if type == "array" then .[] else . end)]
JQ

# 2. Combine all _routes.json into a single flat array
sudo -u sal sh -c "
  find $EXPORT -type f -name '*_routes.json' -size +0 -print0 \
    | xargs -0 jq -s -f $COMBINE \
    > $COMBINED
"
COUNT=$(jq 'length' "$COMBINED")
FILES=$(find "$EXPORT" -type f -name '*_routes.json' -size +0 | wc -l)
echo "combined: $COUNT records from $FILES files"

# 3. Pick a versioned target name
#    default: YYYYMMDD, or YYYYMMDD-HHMMSS if that file already exists
#    override: ./update-config.sh 20261215-experiment
VERSION="${1:-}"
if [ -z "$VERSION" ]; then
    VERSION=$(date +%Y%m%d)
    [ -e "$CADDY_ETC/caddy_config.prod.$VERSION.json" ] && VERSION=$(date +%Y%m%d-%H%M%S)
fi
TARGET=$CADDY_ETC/caddy_config.prod.$VERSION.json
echo "target: $TARGET"

# 4. Splice into the new file (reads the *current* config through the symlink)
sudo -u sal sh -c "
  jq --slurpfile routes $COMBINED \
     -f $SPLICE \
     $LINK \
     > $TARGET
"
sudo chown sal:podman "$TARGET"
sudo restorecon -v "$TARGET"

# 5. Validate the new file before touching the symlink
if ! sal podman exec caddy \
        caddy validate --config "/etc/caddy/caddy_config.prod.$VERSION.json"; then
    echo "validation failed; $LINK is unchanged" >&2
    exit 1
fi

# 6. Atomically repoint the symlink
sudo -u sal sh -c "
  ln -sfn '$(basename "$TARGET")' $LINK.tmp
  mv -T $LINK.tmp $LINK
"

# 7. Restart so Caddy picks up the new target
sal systemctl --user restart caddy.service

# 8. Verify the mapping count in the active version
MAPS=$(sal podman exec caddy sh -c "
  jq '[.. | objects | select(.[\"@id\"]? == \"routing_map\")][0].mappings | length' \
     /etc/caddy/caddy_config.prod.$VERSION.json
")
echo "mappings in active config: $MAPS"
[ "$MAPS" = "$COUNT" ] || echo "WARNING: mapping count mismatch ($MAPS vs $COUNT)" >&2