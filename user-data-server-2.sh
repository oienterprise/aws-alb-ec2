#!/bin/bash
dnf install -y nginx
echo "server 2" > /usr/share/nginx/html/index.html
systemctl enable --now nginx
