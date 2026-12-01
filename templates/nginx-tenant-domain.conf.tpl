# Tenant domain block — included by /home/__USER__/nginx/nginx.conf.
# Served by tenant nginx running as __USER__; PHP executed by __USER__'s FPM pool.
server {
    listen unix:/run/web/__USER__/nginx.sock;
    server_name __DOMAIN__;

    root /home/__USER__/public_html/__DOMAIN__/public_html;
    index index.php index.html;
    access_log /home/__USER__/nginx/access.log;
    error_log  /home/__USER__/nginx/error.log;

    location / { try_files $uri $uri/ =404; }

    location ~ \.php$ {
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_pass unix:/run/php/__USER__-fpm.sock;
    }
    location ~ /\.ht { deny all; }
}
