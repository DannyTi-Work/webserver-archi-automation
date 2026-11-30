<?php
// templates/phpmyadmin-config.php.tpl — WSA drop-in for phpMyAdmin.
// Rendered by setup-phpmyadmin.sh into /etc/phpmyadmin/conf.d/99-wsa.php.
// No user DB passwords and no root account: users log in with their own
// managed database credentials through phpMyAdmin's cookie auth. The only
// password below is the package-created control account for configuration
// storage (phpmyadmin DB), which replaces stale Hestia-era settings.
$cfg['blowfish_secret'] = '__BLOWFISH_SECRET__';

$i = 1;
$cfg['Servers'][$i]['verbose'] = 'WSA managed MariaDB';
$cfg['Servers'][$i]['auth_type'] = 'cookie';
$cfg['Servers'][$i]['host'] = 'localhost';
$cfg['Servers'][$i]['socket'] = '__DB_SOCKET__';
$cfg['Servers'][$i]['extension'] = 'mysqli';
$cfg['Servers'][$i]['AllowNoPassword'] = false;

// Configuration storage. A leftover Hestia conf.d file used controluser 'pma',
// which no longer exists and caused "Access denied" + "controluser failed"
// errors. Use the account dbconfig-common created instead; its phpmyadmin DB
// already holds all the pma__* tables.
$cfg['Servers'][$i]['controluser'] = '__CONTROLUSER__';
$cfg['Servers'][$i]['controlpass'] = '__CONTROLPASS__';
$cfg['Servers'][$i]['pmadb'] = '__CONTROLDB__';
$cfg['Servers'][$i]['bookmarktable'] = 'pma__bookmark';
$cfg['Servers'][$i]['relation'] = 'pma__relation';
$cfg['Servers'][$i]['table_info'] = 'pma__table_info';
$cfg['Servers'][$i]['table_coords'] = 'pma__table_coords';
$cfg['Servers'][$i]['pdf_pages'] = 'pma__pdf_pages';
$cfg['Servers'][$i]['column_info'] = 'pma__column_info';
$cfg['Servers'][$i]['history'] = 'pma__history';
$cfg['Servers'][$i]['recent'] = 'pma__recent';
$cfg['Servers'][$i]['favorite'] = 'pma__favorite';
$cfg['Servers'][$i]['table_uiprefs'] = 'pma__table_uiprefs';
$cfg['Servers'][$i]['tracking'] = 'pma__tracking';
$cfg['Servers'][$i]['userconfig'] = 'pma__userconfig';
$cfg['Servers'][$i]['users'] = 'pma__users';
$cfg['Servers'][$i]['usergroups'] = 'pma__usergroups';
$cfg['Servers'][$i]['navigationhiding'] = 'pma__navigationhiding';
$cfg['Servers'][$i]['savedsearches'] = 'pma__savedsearches';
$cfg['Servers'][$i]['central_columns'] = 'pma__central_columns';
$cfg['Servers'][$i]['designer_settings'] = 'pma__designer_settings';
$cfg['Servers'][$i]['export_templates'] = 'pma__export_templates';

// phpMyAdmin 5 needs a writable temp directory. The panel account owns it;
// the distro default (/var/lib/phpmyadmin/tmp) is www-data-owned.
$cfg['TempDir'] = '__TEMP_DIR__';
$cfg['UploadDir'] = '';
$cfg['SaveDir'] = '';
// Must not exceed PHP's session.gc_maxlifetime (1440 on this stack), or
// phpMyAdmin warns that login cookies expire earlier than configured.
$cfg['LoginCookieValidity'] = 1440;
$cfg['LimitChars'] = 200;
