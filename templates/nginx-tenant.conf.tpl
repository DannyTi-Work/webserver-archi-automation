# Tenant nginx master — runs entirely as __USER__ (systemd --user).
# No `user` directive: the master is already unprivileged.
worker_processes 1;
pid /home/__USER__/nginx/nginx.pid;
error_log /home/__USER__/nginx/error.log warn;

events { worker_connections 128; }

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /home/__USER__/nginx/access.log;

    client_body_temp_path /home/__USER__/nginx/tmp/client_body;
    fastcgi_temp_path     /home/__USER__/nginx/tmp/fastcgi;
    proxy_temp_path       /home/__USER__/nginx/tmp/proxy;
    uwsgi_temp_path       /home/__USER__/nginx/tmp/uwsgi;
    scgi_temp_path        /home/__USER__/nginx/tmp/scgi;

    include /home/__USER__/nginx/domains/*.conf;
}
