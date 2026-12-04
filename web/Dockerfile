# rclone.rougetet.com on Dokploy: docs/ served as-is by nginx.
#
# Built from the root of the repository (.dockerignore keeps only docs/ and
# web/ in the context, so the iOS sources never reach the image). The pages
# load the compiled docs/*.js, so there is nothing to build: run
# scripts/build-site.mjs before committing a change of docs/*.src.jsx.

FROM nginxinc/nginx-unprivileged:1.29-alpine
COPY web/nginx.conf /etc/nginx/conf.d/default.conf
COPY docs/ /usr/share/nginx/html/
EXPOSE 8080
