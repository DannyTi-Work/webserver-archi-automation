<?php
// scripts/panel/logout.php — destroy the panel session and return to login.
declare(strict_types=1);

require_once __DIR__ . '/bootstrap.php';

panel_check_session();
panel_logout();

$path = rtrim((string) (panel_config()['ADMIN_PATH'] ?: '/_wsa-admin'), '/');
header('Location: ' . $path . '/login.php');
exit;
