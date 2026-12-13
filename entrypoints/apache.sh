#!/bin/bash
# --
# Copyright (C) 2021 Znuny GmbH, https://znuny.org/
# --
# This software comes with ABSOLUTELY NO WARRANTY. For details, see
# the enclosed file LICENSE for license information (GPL). If you
# did not receive this file, see https://www.gnu.org/licenses/gpl-3.0.txt.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# --

set -e

# Vars
external_port="${external_port:-80}"
PERSISTENT_CFG="/persistent/Config.pm"
ZNUNY_CFG="/opt/znuny/Kernel/Config.pm"
ZNUNY_HOME="/opt/znuny"
VERSION_FILE="/persistent/version"

export DB_HOST="${DB_HOST:-znuny-db}"
export DB_NAME="${DB_NAME:-znuny}"
export DB_USER="${DB_USER:-znuny}"
export DB_USER_PASS="${DB_USER_PASS:?DB_USER_PASS must be set}"

# Welcome message
echo "Listening on port ${external_port}"

# Setup persistence
if [ -f "$PERSISTENT_CFG" ]; then
    echo "Using persistent Config.pm"
else
    echo "Persistent Config.pm not found, seeding it"
    cp "$ZNUNY_CFG" "$PERSISTENT_CFG"
fi
ln -sf "$PERSISTENT_CFG" "$ZNUNY_CFG"

# Replace a placeholder setting in Config.pm. The value is read from the
# environment by Perl and escaped for a single-quoted Perl string, so it may
# contain any character (quotes, backslashes, slashes, &).
# Usage: set_config <Setting> <placeholder value> <new value>
set_config() {
    CFG_KEY="$1" CFG_OLD="$2" CFG_NEW="$3" perl -pi -e '
        BEGIN {
            ($key, $old, $new) = @ENV{qw(CFG_KEY CFG_OLD CFG_NEW)};
            $new =~ s/([\\\x27])/\\$1/g;
            $from = "\$Self->{$key} = \x27$old\x27;";
            $to   = "\$Self->{$key} = \x27$new\x27;";
        }
        $found += s/\Q$from\E/$to/;
        END { $? = 1 unless $found }
    ' "$PERSISTENT_CFG" || {
        echo "ERROR: $1 placeholder not found in Config.pm — template may have changed" >&2
        exit 1
    }
}

# Configure database connection on fresh install (no version file yet)
if [ ! -f "$VERSION_FILE" ]; then
    echo "Configuring database connection in Config.pm"
    set_config DatabaseHost '127.0.0.1' "$DB_HOST"
    set_config DatabaseUser 'znuny'     "$DB_USER"
    set_config Database     'znuny'     "$DB_NAME"
    set_config DatabasePw   'some-pass' "$DB_USER_PASS"
fi

chown -R znuny:www-data /persistent/Config.pm
chmod -R 770 /persistent/Config.pm

cd "$ZNUNY_HOME"
"$ZNUNY_HOME/bin/znuny.SetPermissions.pl" --znuny-user znuny

# Detect install or upgrade
RELEASE_VERSION=$(grep 'VERSION' "/opt/znuny-staging/RELEASE" 2>/dev/null | head -1 | awk '{print $NF}')
if [ -z "$RELEASE_VERSION" ]; then
    echo "ERROR: could not determine release version from /opt/znuny-staging/RELEASE" >&2
    exit 1
fi

if [ ! -f "$VERSION_FILE" ]; then
    echo "No installation detected, running install script..."
    /usr/local/bin/install.sh
    echo "$RELEASE_VERSION" > "$VERSION_FILE"
    chown znuny:www-data "$VERSION_FILE"
else
    INSTALLED_VERSION=$(cat "$VERSION_FILE")
    if [ "$INSTALLED_VERSION" != "$RELEASE_VERSION" ]; then
        # Parse version components
        INSTALLED_MAJOR=$(echo "$INSTALLED_VERSION" | cut -d. -f1)
        INSTALLED_MINOR=$(echo "$INSTALLED_VERSION" | cut -d. -f2)
        NEW_MAJOR=$(echo "$RELEASE_VERSION" | cut -d. -f1)
        NEW_MINOR=$(echo "$RELEASE_VERSION" | cut -d. -f2)

        if [ "$INSTALLED_MAJOR" != "$NEW_MAJOR" ]; then
            export UPDATE_TYPE="major"
        elif [ "$INSTALLED_MINOR" != "$NEW_MINOR" ]; then
            export UPDATE_TYPE="minor"
        else
            export UPDATE_TYPE="patch"
        fi

        echo "Version change detected: $INSTALLED_VERSION -> $RELEASE_VERSION ($UPDATE_TYPE update)"

        # Back up the database before anything is changed. A failed backup
        # stops the upgrade; set UPGRADE_BACKUP=false to skip it.
        if [ "${UPGRADE_BACKUP:-true}" = "true" ]; then
            BACKUP_DIR="/persistent/backups"
            BACKUP_FILE="$BACKUP_DIR/${DB_NAME}-${INSTALLED_VERSION}-$(date +%Y%m%d-%H%M%S).sql.gz"
            mkdir -p "$BACKUP_DIR"
            chmod 700 "$BACKUP_DIR"
            echo "Backing up database to $BACKUP_FILE"
            if ! ( set -o pipefail
                   MYSQL_PWD="$DB_USER_PASS" mysqldump -h "$DB_HOST" -u "$DB_USER" \
                       --single-transaction "$DB_NAME" \
                       | gzip > "$BACKUP_FILE" ); then
                rm -f "$BACKUP_FILE"
                echo "ERROR: database backup failed, upgrade aborted" >&2
                exit 1
            fi
            chmod 600 "$BACKUP_FILE"
        else
            echo "UPGRADE_BACKUP=false, skipping database backup"
        fi

        export INSTALLED_VERSION
        export NEW_VERSION="$RELEASE_VERSION"
        gosu znuny /usr/local/bin/upgrade.sh
        echo "$RELEASE_VERSION" > "$VERSION_FILE"
        chown znuny:www-data "$VERSION_FILE"
    else
        echo "Znuny $RELEASE_VERSION already installed, no action needed."
    fi
fi

# Setup Apache Znuny config (shared volume is now available)
if [ ! -f /etc/apache2/conf-available/zzz_znuny.conf ]; then
    ln -s /opt/znuny/scripts/apache2-httpd.include.conf /etc/apache2/conf-available/zzz_znuny.conf
    a2enconf zzz_znuny
fi

# Set default interface redirect
DEFAULT_INTERFACE="${DEFAULT_INTERFACE:-agent}"
if [ "$DEFAULT_INTERFACE" = "customer" ]; then
    DEFAULT_PAGE="customer.pl"
else
    DEFAULT_PAGE="index.pl"
fi
sed -i "s|URL=/znuny/[a-z_]*\.pl|URL=/znuny/${DEFAULT_PAGE}|" /opt/znuny/var/httpd/htdocs/index.html

# Move to Main process
# Apache must start as root (to bind port 80 and open log files),
# it drops to www-data for worker processes via APACHE_RUN_USER.
exec "$@"
