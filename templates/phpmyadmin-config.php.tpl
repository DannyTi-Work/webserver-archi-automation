<?php
// templates/phpmyadmin-config.php.tpl — WSA drop-in for phpMyAdmin.
// Rendered by setup-phpmyadmin.sh into /etc/phpmyadmin/conf.d/99-wsa.php.
// Deliberately no DB password and no root account: users log in with their own
// managed database credentials through phpMyAdmin's cookie auth.
$cfg['blowfish_secret'] = '__BLOWFISH_SECRET__';

$i = 1;
$cfg['Servers'][$i]['verbose'] = 'WSA managed MariaDB';
$cfg['Servers'][$i]['auth_type'] = 'cookie';
$cfg['Servers'][$i]['host'] = 'localhost';
$cfg['Servers'][$i]['socket'] = '__DB_SOCKET__';
$cfg['Servers'][$i]['extension'] = 'mysqli';
$cfg['Servers'][$i]['AllowNoPassword'] = false;

// phpMyAdmin 5 needs a writable temp directory. The panel account owns it;
// the distro default (/var/lib/phpmyadmin/tmp) is www-data-owned.
$cfg['TempDir'] = '__TEMP_DIR__';
$cfg['UploadDir'] = '';
$cfg['SaveDir'] = '';
$cfg['LoginCookieValidity'] = 3600;
$cfg['LimitChars'] = 200;
