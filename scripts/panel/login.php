<?php
// scripts/panel/login.php — per-user panel login against managed bcrypt hashes.
// No Basic Auth: this form is the single gate. nginx still enforces TLS,
// the admin-path allowlist and the rate limit.
declare(strict_types=1);

require_once __DIR__ . '/bootstrap.php';

panel_check_session();
if (panel_current_user() !== null) {
    $path = rtrim((string) (panel_config()['ADMIN_PATH'] ?: '/_wsa-admin'), '/');
    header('Location: ' . $path . '/index.php');
    exit;
}

$csrf = csrf_token();
$error = '';
$user = '';

if ($_SERVER['REQUEST_METHOD'] === 'POST') {
    $user = trim((string) ($_POST['user'] ?? ''));
    $password = (string) ($_POST['password'] ?? '');
    $ip = (string) ($_SERVER['REMOTE_ADDR'] ?? '');

    if (!csrf_valid(isset($_POST['csrf_token']) ? (string) $_POST['csrf_token'] : null)) {
        $error = 'Invalid form token. Please try again.';
    } elseif (panel_login_locked($ip)) {
        $error = 'Too many failed attempts. Please wait a few minutes.';
        panel_login_log($user, $ip, 'locked');
    } elseif (panel_login($user, $password)) {
        panel_login_log($user, $ip, 'success');
        $path = rtrim((string) (panel_config()['ADMIN_PATH'] ?: '/_wsa-admin'), '/');
        header('Location: ' . $path . '/index.php');
        exit;
    } else {
        panel_login_log($user, $ip, 'failure');
        $error = 'Invalid username or password, or the account is suspended.';
    }
}
?>
<!doctype html>
<html lang="en">

<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Sign in — WSA Control Panel</title>
  <style>
    :root {
      --bg: #0f1419;
      --card: #1a222b;
      --line: #2b3744;
      --fg: #e6edf3;
      --muted: #8b98a5;
      --bad: #f85149;
      --accent: #58a6ff;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 24px;
      background: var(--bg);
      color: var(--fg);
      font: 14px/1.5 system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
    }
    .login {
      width: 100%;
      max-width: 380px;
      background: var(--card);
      border: 1px solid var(--line);
      border-radius: 8px;
      padding: 24px;
    }
    h1 { font-size: 18px; margin: 0 0 4px; }
    .sub { color: var(--muted); font-size: 12px; margin-bottom: 20px; }
    form { display: flex; flex-direction: column; gap: 12px; }
    label { display: flex; flex-direction: column; gap: 4px; font-size: 12px; color: var(--muted); }
    input {
      background: var(--bg);
      color: var(--fg);
      border: 1px solid var(--line);
      border-radius: 5px;
      padding: 8px 10px;
      font-size: 14px;
    }
    input:focus { outline: 1px solid var(--accent); }
    button {
      background: var(--accent);
      color: #06121f;
      border: 0;
      border-radius: 5px;
      padding: 9px 12px;
      font-weight: 600;
      font-size: 14px;
      cursor: pointer;
    }
    .error { color: var(--bad); font-size: 13px; margin: 0; }
    .foot { color: var(--muted); font-size: 12px; margin-top: 18px; }
  </style>
</head>

<body>
  <div class="login">
    <h1>WSA Control Panel</h1>
    <div class="sub">Sign in with your WSA user account</div>
    <?php if ($error !== ''): ?>
      <p class="error"><?= htmlspecialchars($error, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
    <?php endif; ?>
    <form method="post" action="">
      <input type="hidden" name="csrf_token" value="<?= htmlspecialchars($csrf, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
      <label>Username
        <input name="user" value="<?= htmlspecialchars($user, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required autocomplete="username" autofocus>
      </label>
      <label>Password
        <input name="password" type="password" required autocomplete="current-password">
      </label>
      <button type="submit">Sign in</button>
    </form>
    <div class="foot">Admin sees all resources; a user sees only resources it owns.</div>
  </div>
</body>

</html>
