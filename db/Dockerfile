FROM postgres:16.4-alpine3.20

ENV POSTGRES_HOST_AUTH_METHOD=trust

COPY entrypoint.sh /docker-entrypoint-initdb.d/entrypoint.sh
COPY db-entrypoint.sh load-dump.sh dump-common.sh db-dump.sh /usr/local/bin/

# The second socket is in the dump volume, so the package's other services on that volume reach the server without a
# network.
ENTRYPOINT ["db-entrypoint.sh"]
CMD ["postgres", "-c", "unix_socket_directories=/var/run/postgresql,/var/lib/postgresql/dump/run"]
