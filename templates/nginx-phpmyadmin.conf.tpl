    # ------------------------------------------------------------------
    # phpMyAdmin — gated by a panel-session auth_request subrequest so
    # every file under this path (PHP and static) requires a login.
    # ------------------------------------------------------------------
    location = __ADMIN_PATH__/pma-auth {
        internal;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root__ADMIN_PATH__/pma-auth.php;
        fastcgi_param QUERY_STRING "";
        fastcgi_pass_request_body off;
        fastcgi_param CONTENT_LENGTH "";
        fastcgi_pass  unix:__PHP_FPM_SOCKET__;
    }

    location @pma_login {
        return 302 __ADMIN_PATH__/login.php;
    }

    # Keep this before the general admin PHP regex so phpMyAdmin's PHP files
    # get the larger import body size and the session gate.
    location ~ ^__ADMIN_PATH__/phpmyadmin/.+\.php$ {
        auth_request __ADMIN_PATH__/pma-auth;
        error_page 401 = @pma_login;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param PATH_INFO       $fastcgi_path_info;
        fastcgi_pass  unix:__PHP_FPM_SOCKET__;
        fastcgi_read_timeout 600;
        fastcgi_send_timeout 600;
        client_max_body_size __PMA_BODY_SIZE__;
        limit_req zone=wsa_panel burst=10 nodelay;
    }

    location __ADMIN_PATH__/phpmyadmin/ {
        auth_request __ADMIN_PATH__/pma-auth;
        error_page 401 = @pma_login;
        try_files $uri $uri/ =404;
    }
