# Front nginx vhost — proxies to the tenant's unix socket only.
# Front nginx (www-data) never opens tenant files or traverses tenant homes.
server {
    listen 80;
    server_name __SERVER_NAMES__;

    access_log /var/log/nginx/__DOMAIN__.access.log;
    error_log  /var/log/nginx/__DOMAIN__.error.log;

    location / {
        proxy_pass http://unix:/run/web/__USER__/nginx.sock;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location ~ /\.ht {
        deny all;
    }
}
