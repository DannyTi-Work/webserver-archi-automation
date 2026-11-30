<?php
// scripts/panel/pma-auth.php — nginx auth_request subrequest for phpMyAdmin.
// Returns 200 only for a live, active panel session; 401 makes nginx redirect
// the browser to login.php. Installed into the panel path by setup-phpmyadmin.sh.
declare(strict_types=1);

require_once __DIR__ . '/bootstrap.php';

panel_check_session();

header('Cache-Control: no-store');
if (panel_current_user() === null) {
    http_response_code(401);
    exit;
}
http_response_code(200);
