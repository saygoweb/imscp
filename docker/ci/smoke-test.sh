#!/usr/bin/env bash
#
# Check that a CI image stands on its own: boot it with no checkout mounted and
# make sure the services, the database and the panel's bootstrap all answer.
#
#   docker/ci/smoke-test.sh <image:tag>

set -euo pipefail

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 1 ] || die "usage: smoke-test.sh <image:tag>"
CONTAINER="imscp-ci-smoke-$$"

cleanup() {
    rc=$?
    [ "$rc" -eq 0 ] || ci_failed_units "$CONTAINER"
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    exit "$rc"
}
trap cleanup EXIT

ci_boot "$CONTAINER" "$1"

for unit in mariadb imscp_panel imscp_daemon nginx apache2; do
    docker exec "$CONTAINER" systemctl is-active --quiet "$unit" \
        || die "$unit is not running"
done
log "services up"

# No tool is installed in the CI image, so no tools PHP-FPM instance may exist.
if docker exec "$CONTAINER" sh -c 'ls -d /etc/php/*-imscp_tools 2>/dev/null' | grep -q .; then
    die "a tools PHP-FPM instance exists although no tool is installed"
fi
docker exec "$CONTAINER" test -f /etc/nginx/imscp_fastcgi_params.conf \
    || die "/etc/nginx/imscp_fastcgi_params.conf is missing"
log "no tools PHP-FPM instance; fastcgi params in place"

docker exec "$CONTAINER" sh -c \
    'mysql --batch --skip-column-names -e "SELECT COUNT(*) FROM admin" "$(sed -n "s/^DATABASE_NAME[[:space:]]*=[[:space:]]*//p" /etc/imscp/imscp.conf)"' \
    >/dev/null || die "the i-MSCP database does not answer"
log "database answers"

docker exec "$CONTAINER" sudo -u vu2000 php7.4 -r \
    'require "/var/www/imscp/gui/include/imscp-lib.php"; echo "panel bootstrapped\n";' \
    || die "the panel does not bootstrap"

# The panel opens these server configuration files itself (SQL database and
# user pages, mail pages, PHP editor) through the i-MSCP group; see #16.
for file in mysql/mysql.data postfix/postfix.data php/php.data; do
    docker exec "$CONTAINER" sudo -u vu2000 test -r "/etc/imscp/$file" \
        || die "the panel cannot read /etc/imscp/$file"
done
log "panel can read the server configuration files"
