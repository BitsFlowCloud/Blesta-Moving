#!/bin/bash
set -e

# Define log file and target directory
LOGFILE="/var/log/install_blesta_env.log"
TARGET_DIR="/home/blesta"
exec > >(tee -a "$LOGFILE") 2>&1

echo "========================================="
echo "  Blesta Migration Environment Setup Script (V4 - /home/blesta Edition)"
echo "========================================="

#########################################
# 0. Check Root Privileges
#########################################
if [ "$EUID" -ne 0 ]; then
    echo "❗ Please run this script as root."
    exit 1
fi

#########################################
# 1. System Update & Base Components
#########################################
echo "=== [1/7] Updating system and installing base components ==="
dnf -y update
dnf -y install epel-release
dnf -y install https://rpms.remirepo.net/enterprise/remi-release-$(rpm -E %{rhel}).rpm
# Install Apache, SSL, Certbot, unzip, and policycoreutils (for SELinux management)
dnf -y install httpd mod_ssl certbot python3-certbot-apache unzip policycoreutils-python-utils

#########################################
# 2. Install PHP 8.2 (Remi) & Extensions
#########################################
echo "=== [2/7] Installing PHP 8.2 and required Blesta extensions ==="
dnf module reset php -y
dnf module enable php:remi-8.2 -y

dnf -y install \
    php82 php82-php-cli php82-php-common php82-php-fpm \
    php82-php-mysqlnd php82-php-pdo php82-php-mbstring \
    php82-php-xml php82-php-gd php82-php-intl \
    php82-php-imap php82-php-bcmath php82-php-gmp \
    php82-php-soap php82-php-exif php82-php-zip \
    php82-php-curl php82-php-sockets php82-php-sqlite3 \
    php82-php-opcache php82-php-pear php82-php-process \
    php82-php-ioncube-loader oniguruma5php gd3php

# Create symlink for php binary (compatibility for official cron jobs)
if [ ! -f /usr/bin/php ]; then
    ln -s /usr/bin/php82 /usr/bin/php
    echo "Symlink created: /usr/bin/php -> /usr/bin/php82"
fi

#########################################
# 3. Configure PHP-FPM
#########################################
echo "=== [3/7] Optimizing PHP-FPM communication ==="
FPM_CONF="/etc/opt/remi/php82/php-fpm.d/www.conf"
if [ -f "$FPM_CONF" ]; then
    cp "$FPM_CONF" "${FPM_CONF}.bak"
    # Force use of Socket
    sed -i 's|^listen = .*|listen = /var/run/php82-php-fpm.sock|g' "$FPM_CONF"
    # Fix owner/group to apache
    sed -i 's|^;listen.owner = .*|listen.owner = apache|g' "$FPM_CONF"
    sed -i 's|^;listen.group = .*|listen.group = apache|g' "$FPM_CONF"
    sed -i 's|^listen.acl_users = .*|;listen.acl_users = apache,nginx|g' "$FPM_CONF"
    sed -i 's|^user = .*|user = apache|g' "$FPM_CONF"
    sed -i 's|^group = .*|group = apache|g' "$FPM_CONF"
    echo "PHP-FPM configuration updated to use sockets."
fi
systemctl enable php82-php-fpm
systemctl restart php82-php-fpm

#########################################
# 4. Install MariaDB
#########################################
echo "=== [4/7] Installing MariaDB ==="
dnf -y install mariadb mariadb-server
systemctl enable mariadb
systemctl start mariadb

#########################################
# 5. Prepare Directory & SELinux (Critical)
#########################################
echo "=== [5/7] Preparing $TARGET_DIR directory and SELinux context ==="

# Create directory
if [ ! -d "$TARGET_DIR" ]; then
    mkdir -p "$TARGET_DIR"
    echo "✅ Directory created: $TARGET_DIR"
fi

# Configure SELinux to allow Apache access to /home/blesta
# This is critical to prevent 403 Forbidden errors on RedHat-based systems
echo "Configuring SELinux context..."
semanage fcontext -a -t httpd_sys_rw_content_t "${TARGET_DIR}(/.*)?"
restorecon -Rv "${TARGET_DIR}"
# Allow httpd to read user home directories (extra safety measure)
setsebool -P httpd_enable_homedirs 1

#########################################
# 6. Configure Apache & Domain
#########################################
echo ""
echo "👉 Please enter your Blesta domain name (e.g., billing.example.com): "
while true; do
    read -p "Domain: " DOMAIN_NAME
    if [ -n "$DOMAIN_NAME" ]; then break; fi
done

echo "Configuring Apache VirtualHost for $TARGET_DIR ..."

cat >/etc/httpd/conf.d/blesta.conf <<EOF
<VirtualHost *:80>
    ServerName ${DOMAIN_NAME}
    DocumentRoot ${TARGET_DIR}
    
    <Directory ${TARGET_DIR}>
        Options -Indexes +FollowSymLinks +MultiViews
        AllowOverride All
        Require all granted
    </Directory>

    # Match the PHP-FPM Socket defined in Step 3
    <FilesMatch \.php$>
        SetHandler "proxy:unix:/var/run/php82-php-fpm.sock|fcgi://localhost"
    </FilesMatch>

    ErrorLog /var/log/httpd/${DOMAIN_NAME}_error.log
    CustomLog /var/log/httpd/${DOMAIN_NAME}_access.log combined
</VirtualHost>
EOF

systemctl restart httpd

#########################################
# 7. Generate 'Post-Extraction Fix Script'
#########################################
# Since files are extracted manually by the user, they might be owned by root.
# We generate a helper script to fix ownership, permissions, and Cron jobs instantly.

FIX_SCRIPT="/root/fix_blesta_perms.sh"
cat >"$FIX_SCRIPT" <<EOF
#!/bin/bash
echo "=== Fixing permissions for $TARGET_DIR ==="
# Fix ownership to apache
chown -R apache:apache $TARGET_DIR
# Fix directory permissions to 755
find $TARGET_DIR -type d -exec chmod 755 {} \;
# Fix file permissions to 644
find $TARGET_DIR -type f -exec chmod 644 {} \;
# Refresh SELinux context
restorecon -Rv $TARGET_DIR
# Add Cron job (if not exists)
if ! crontab -l | grep -q "$TARGET_DIR/index.php cron"; then
    (crontab -l 2>/dev/null; echo "*/5 * * * * /usr/bin/php $TARGET_DIR/index.php cron >/dev/null 2>&1") | crontab -
    echo "✅ Cron job added successfully."
else
    echo "✅ Cron job already exists, skipping."
fi
echo "=== Permission fix complete! Site should be accessible. ==="
EOF
chmod +x "$FIX_SCRIPT"

#########################################
# 8. Final Instructions
#########################################
echo ""
echo "========================================="
echo "✅ Environment Setup Complete! Next Steps:"
echo "========================================="
echo "1. Upload and unzip your Blesta backup (files & database) to: $TARGET_DIR"
echo "   (Ensure index.php is directly inside $TARGET_DIR)"
echo ""
echo "2. Edit the database configuration:"
echo "   vim $TARGET_DIR/config/blesta.php"
echo "   (Update DB user, password, host, etc.)"
echo ""
echo "3. Import your old database (if you have a .sql file):"
echo "   mysql -u root < /path/to/your/database.sql"
echo "   (Note: Current MariaDB root password is empty)"
echo ""
echo "4. [IMPORTANT] Run the permission fix script:"
echo "   $FIX_SCRIPT"
echo ""
echo "5. Finally, install SSL (ensure DNS propagates first):"
echo "   certbot --apache -d $DOMAIN_NAME"
echo "========================================="