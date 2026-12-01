[Unit]
Description=Tenant nginx for __USER__

[Service]
Type=forking
PIDFile=/home/__USER__/nginx/nginx.pid
ExecStartPre=/usr/sbin/nginx -t -c /home/__USER__/nginx/nginx.conf
ExecStart=/usr/sbin/nginx -c /home/__USER__/nginx/nginx.conf
ExecStartPost=/bin/sh -c '/usr/bin/chgrp wsafront /run/web/__USER__/nginx.sock && /bin/chmod 0660 /run/web/__USER__/nginx.sock'
ExecReload=/usr/sbin/nginx -c /home/__USER__/nginx/nginx.conf -s reload
ExecStop=/usr/sbin/nginx -c /home/__USER__/nginx/nginx.conf -s quit

[Install]
WantedBy=default.target
