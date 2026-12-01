<?php
// templates/router.php.tpl — per-site all-PHP front controller.
// nginx passes every request here with a FIXED SCRIPT_FILENAME; it never
// stats or opens anything under the tenant's home. All filesystem access
// happens in this PHP-FPM worker, which runs as the owning user.
declare(strict_types=1);

$root = realpath(__DIR__);
if ($root === false) {
    http_response_code(500);
    exit;
}

function serve_php(string $file, string $scriptName): void
{
    chdir(dirname($file));
    $_SERVER['SCRIPT_FILENAME'] = $file;
    $_SERVER['SCRIPT_NAME'] = $scriptName;
    $_SERVER['PHP_SELF'] = $scriptName;
    include $file;
}

function serve_static(string $file): void
{
    $mime = function_exists('mime_content_type') ? mime_content_type($file) : false;
    if (!$mime) {
        $ext = strtolower(pathinfo($file, PATHINFO_EXTENSION));
        $mime = match ($ext) {
            'css' => 'text/css',
            'js' => 'application/javascript',
            'json' => 'application/json',
            'xml' => 'application/xml',
            'svg' => 'image/svg+xml',
            'png' => 'image/png',
            'jpg', 'jpeg' => 'image/jpeg',
            'gif' => 'image/gif',
            'webp' => 'image/webp',
            'ico' => 'image/x-icon',
            'woff' => 'font/woff',
            'woff2' => 'font/woff2',
            'ttf' => 'font/ttf',
            'txt', 'md' => 'text/plain',
            'pdf' => 'application/pdf',
            'zip' => 'application/zip',
            default => 'application/octet-stream',
        };
    }
    header('Content-Type: ' . $mime);
    header('Content-Length: ' . (string) filesize($file));
    header('Cache-Control: public, max-age=3600');
    readfile($file);
}

$uri = (string) (parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH) ?: '/');
$path = '/' . ltrim(rawurldecode($uri), '/');
$target = realpath($root . $path);

// realpath() also resolves symlinks: anything pointing outside the docroot
// fails this check and falls through to the front controller instead of
// leaking files from another user's tree.
if ($target !== false && ($target === $root || strpos($target, $root . DIRECTORY_SEPARATOR) === 0)) {
    if ($target === $root) {
        $index = $root . '/index.php';
        if (is_file($index)) {
            serve_php($index, '/index.php');
            exit;
        }
    } elseif (is_file($target)) {
        if (strtolower(pathinfo($target, PATHINFO_EXTENSION)) === 'php') {
            serve_php($target, $path);
        } else {
            serve_static($target);
        }
        exit;
    } elseif (is_dir($target)) {
        $index = $target . '/index.php';
        if (is_file($index)) {
            serve_php($index, rtrim($path, '/') . '/index.php');
            exit;
        }
    }
}

// No matching file: WordPress pretty permalinks (or a clean 404 for static).
$front = $root . '/index.php';
if (is_file($front)) {
    serve_php($front, '/index.php');
    exit;
}
http_response_code(404);
echo "Not found\n";
