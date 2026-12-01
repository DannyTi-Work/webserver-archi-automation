server {
    listen 443 ssl;
    server_name __SERVER_NAMES__;

    access_log /var/log/nginx/__DOMAIN__.access.log;
    error_log  /var/log/nginx/__DOMAIN__.error.log;

    client_max_body_size 16m;

    # All-PHP front controller: nginx never stats or opens a file under the
    # tenant's home. SCRIPT_FILENAME is a literal string handed to PHP-FPM,
    # not a path nginx resolves. No root, index, try_files or static location.
    location / {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME __DOCROOT__/router.php;
        fastcgi_param SCRIPT_NAME /index.php;
        fastcgi_pass  unix:__PHP_SOCKET__;
        fastcgi_read_timeout 600;
        fastcgi_send_timeout 600;
    }

    # Regex match on the URI only — no filesystem access.
    location ~ /\. {
        deny all;
    }

    # Same directives certbot's nginx installer writes, pointing at the
    # existing lineage. Renewals update these files; the deploy hook reloads
    # nginx, so no re-issuance is needed to (re)install a valid certificate.
    ssl_certificate     /etc/letsencrypt/live/__DOMAIN__/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/__DOMAIN__/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;
}

server {
    listen 80;
    server_name __SERVER_NAMES__;
    return 301 https://$host$request_uri;
}
