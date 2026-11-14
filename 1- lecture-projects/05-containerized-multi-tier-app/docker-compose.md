# Docker Compose File --- Line-by-Line Explanation

This document explains the supplied `compose.yaml` file, including what
each key does, why it is used, how the services communicate, and several
important points to verify.

## 1. Understanding the overall structure

``` yaml
services:
  db01:
  mc01:
  rmq01:
  app01:
  web01:

volumes:
networks:
secrets:
```

-   `services`: Defines the containers that Docker Compose will create
    and manage.
-   `volumes`: Defines named storage volumes that can survive container
    replacement.
-   `networks`: Defines the Docker network used by the containers.
-   `secrets`: Defines sensitive files that Compose mounts into selected
    containers.

The application has five services:

  Service   Purpose
  --------- -----------------------------------------
  `db01`    MySQL database
  `mc01`    Memcached caching service
  `rmq01`   RabbitMQ message broker
  `app01`   Java application running in Tomcat
  `web01`   Nginx reverse proxy exposed to the host

The intended request path is:

``` text
Client / Browser
      |
      | HTTP :80
      v
   Nginx (web01)
      |
      | Docker network
      v
 Tomcat App (app01)
   |       |       |
   v       v       v
 MySQL  Memcached RabbitMQ
 db01     mc01      rmq01
```

Services can resolve one another by their Compose service names on the
shared network. For example, the application should normally use `db01`
as its MySQL hostname, `mc01` as its Memcached hostname, and `rmq01` as
its RabbitMQ hostname, assuming those are the hostnames configured in
the application.

------------------------------------------------------------------------

## 2. The `services` section

``` yaml
services:
```

This starts the service definitions. Each child key, such as `db01`, is
a Compose service name. Compose uses that name for service management
and, on a shared network, DNS-based service discovery.

## 3. MySQL database --- `db01`

``` yaml
db01:
```

Defines the MySQL service. Other containers on `vprofile-network` can
connect to it using hostname `db01`.

``` yaml
image: ${MYSQL_IMAGE}
```

Tells Docker which image to use. `${MYSQL_IMAGE}` is a variable
interpolated from the shell environment or a Compose `.env` file.

For example, `.env` might contain:

``` dotenv
MYSQL_IMAGE=mysql:8.0
```

Using a variable makes it easier to change the image without editing the
Compose file. Make sure the variable is defined before running Compose.

``` yaml
container_name: ${DB_CONTAINER_NAME}
```

Sets an explicit container name instead of allowing Compose to generate
one. The value comes from `.env` or the shell.

Example:

``` dotenv
DB_CONTAINER_NAME=vprofile-db
```

Explicit container names can be convenient for administration, but they
reduce flexibility: Compose cannot scale a service to multiple
containers when a fixed `container_name` is set.

``` yaml
restart: unless-stopped
```

Configures the container restart policy:

-   Docker restarts it if the process exits unexpectedly.
-   Docker restarts it after a daemon restart, unless the container was
    explicitly stopped.
-   If you manually stop it, Docker does not automatically start it
    again until you start it yourself.

This is a restart policy, not a health-recovery policy. A failed health
check alone does not cause Docker to restart the container.

``` yaml
environment:
  MYSQL_ROOT_PASSWORD_FILE: /run/secrets/mysql_root_password
  MYSQL_DATABASE: ${MYSQL_DATABASE}
```

Passes environment variables to the MySQL container.

-   `MYSQL_ROOT_PASSWORD_FILE` tells the official MySQL image to read
    the root password from the specified file. The file is mounted by
    the `secrets` entry below.
-   `MYSQL_DATABASE` asks the image's initialization process to create
    this database when initializing a new, empty data directory.
-   `${MYSQL_DATABASE}` is read from the shell or `.env` file.

Example `.env` entry:

``` dotenv
MYSQL_DATABASE=vprofile
```

The `_FILE` convention is supported by the official MySQL image for this
setting. It helps avoid placing the actual root password directly in the
Compose YAML.

``` yaml
secrets:
  - mysql_root_password
```

Grants this service access to the Compose secret named
`mysql_root_password`. Inside the container, Compose mounts it at:

``` text
/run/secrets/mysql_root_password
```

The secret's source file is defined in the top-level `secrets` section
near the end of this document.

``` yaml
volumes:
  - mysql_data:/var/lib/mysql
```

Mounts the named volume `mysql_data` into MySQL's data directory.

-   `/var/lib/mysql` is where MySQL stores its database files in the
    container.
-   `mysql_data` is a Docker-managed volume declared in the top-level
    `volumes` section.
-   The data remains when the container is removed and recreated, as
    long as the volume is not deleted.

This is essential for database persistence. Removing a container is not
the same as deleting its named volume.

``` yaml
  - ./database/init/db_backup.sql:/docker-entrypoint-initdb.d/db_backup.sql:ro
```

Bind-mounts an SQL file from the project directory into the MySQL
image's initialization directory.

-   `./database/init/db_backup.sql` is the file on the host, relative to
    the Compose file's directory.
-   `/docker-entrypoint-initdb.d/db_backup.sql` is the path inside the
    container.
-   `:ro` means read-only: the container can read the file but cannot
    modify it.

The official MySQL image processes supported `.sql` files in
`/docker-entrypoint-initdb.d` during first-time initialization of an
empty data directory. It does **not** automatically re-import this file
every time the container starts. If `mysql_data` already contains an
initialized database, changing the SQL file will not normally re-run it.

``` yaml
networks:
  - vprofile-network
```

Connects MySQL to the Docker network named `vprofile-network`. Other
services attached to this network can reach MySQL using `db01` and the
MySQL port, normally `3306`.

``` yaml
healthcheck:
```

Defines a command Docker periodically runs to decide whether the
container is healthy. A container can be running but not yet ready to
accept database connections.

``` yaml
  test:
    - CMD-SHELL
    - 'mysqladmin ping -h 127.0.0.1 -uroot -p"$$(cat /run/secrets/mysql_root_password)" --silent'
```

Runs a shell command inside the container.

-   `CMD-SHELL` asks Docker to execute the test through a shell.
-   `mysqladmin ping` checks whether the MySQL server responds.
-   `-h 127.0.0.1` connects to MySQL through the local loopback
    interface inside the container.
-   `-uroot` uses the MySQL root account.
-   `-p...` supplies the password read from the mounted secret.
-   `--silent` suppresses normal success output.

The doubled dollar sign, `$$`, is important. Compose converts `$$` to a
literal `$`, preventing Compose from trying to substitute `$(cat ...)`
on the host. The shell inside the container then runs `cat` and reads
the secret.

``` yaml
  interval: 10s
```

Runs the health check every 10 seconds.

``` yaml
  timeout: 5s
```

Marks an individual health-check attempt as failed if it takes longer
than 5 seconds.

``` yaml
  retries: 10
```

Docker marks the container unhealthy after the configured number of
consecutive failed checks. A successful check resets the
consecutive-failure count.

``` yaml
  start_period: 40s
```

Provides a startup grace period of 40 seconds. Failures during this
period do not count toward the retry threshold while the service is
starting, although a successful check can mark it healthy.

``` yaml
security_opt:
  - no-new-privileges:true
```

Enables the Linux `no-new-privileges` security setting for the
container. It prevents processes from gaining additional privileges
through mechanisms such as set-user-ID or set-group-ID executables. It
is a useful hardening measure, but it does not replace running with a
non-root user, limiting capabilities, or applying other security
controls.

``` yaml
stop_grace_period: 1m
```

Gives the container up to one minute to stop gracefully after Docker
sends its stop signal. If it has not stopped by then, Docker forcefully
terminates it.

This is useful for a database because it gives MySQL time to shut down
cleanly and flush data.

------------------------------------------------------------------------

## 4. Memcached --- `mc01`

``` yaml
mc01:
```

Defines the Memcached service. The application can reach it using
hostname `mc01` on the default Memcached port `11211`.

``` yaml
image: memcached:1.6-alpine
```

Uses the Memcached 1.6 image based on Alpine Linux. The version tag is
more predictable than using `latest`, although a production deployment
should consider pinning an exact patch version or image digest.

``` yaml
container_name: vprofile-memcached
```

Assigns a fixed container name for easier administration.

``` yaml
restart: unless-stopped
```

Restarts the container after an unexpected exit or Docker daemon restart
unless it was explicitly stopped.

``` yaml
command:
  - -m
  - "128"
  - -c
  - "1024"
  - -t
  - "4"
  - -l
  - 0.0.0.0
```

Overrides the image's default command arguments and configures
Memcached:

-   `-m 128`: Sets the maximum cache memory to 128 MB.
-   `-c 1024`: Sets the maximum number of simultaneous connections to
    1024.
-   `-t 4`: Uses four worker threads.
-   `-l 0.0.0.0`: Listens on all IPv4 interfaces inside the container.

The YAML list is equivalent to passing these arguments to the Memcached
process. The `-l 0.0.0.0` setting makes it reachable through the
container network interfaces. It does not publish the port to the host
by itself.

``` yaml
networks:
  - vprofile-network
```

Connects Memcached to the shared application network.

``` yaml
healthcheck:
```

Defines a check that verifies Memcached responds to its text protocol.

``` yaml
  test:
    - CMD-SHELL
    - "printf 'version\\r\\n' | nc 127.0.0.1 11211 | grep -q VERSION"
```

Sends the Memcached `version` command to the local service:

-   `printf` sends the text `version` followed by carriage-return and
    newline characters.
-   `nc` (netcat) opens a TCP connection to `127.0.0.1` on port `11211`.
-   `grep -q VERSION` checks that the response contains `VERSION`.
-   `-q` makes `grep` quiet; it only reports success or failure through
    its exit code.

If the image does not contain `nc` or `grep`, this health check will
fail even if Memcached itself is running. Verify the utilities in the
selected image if the service remains unhealthy.

``` yaml
  interval: 15s
  timeout: 5s
  retries: 5
  start_period: 10s
```

-   `interval: 15s`: Runs the test every 15 seconds.
-   `timeout: 5s`: Allows up to five seconds for one test.
-   `retries: 5`: Requires five consecutive failed checks before marking
    the container unhealthy.
-   `start_period: 10s`: Allows a short startup grace period.

``` yaml
security_opt:
  - no-new-privileges:true
```

Prevents processes in this container from gaining extra privileges
through set-user-ID or set-group-ID execution.

There is no `ports` entry for Memcached. That is intentional in this
design: the application accesses it over the private Compose network,
and it is not directly published on the Docker host.

------------------------------------------------------------------------

## 5. RabbitMQ --- `rmq01`

``` yaml
rmq01:
```

Defines the RabbitMQ message broker service. Other containers on the
same network can reach it by the hostname `rmq01`.

``` yaml
image: rabbitmq:3.13-management
```

Uses RabbitMQ 3.13 with the management plugin included. The management
image provides the web-based management interface as well as the AMQP
broker.

The standard ports are `5672` for AMQP and `15672` for the management
interface. They are not published to the host in this Compose file.

``` yaml
container_name: vprofile-rabbitmq
```

Sets a fixed container name.

``` yaml
hostname: rmq01
```

Sets the container's hostname to `rmq01`. RabbitMQ uses its node
identity and hostname as part of its internal operation, so a stable
hostname can help maintain a predictable node identity.

``` yaml
restart: unless-stopped
```

Restarts the service after unexpected exits unless it was explicitly
stopped.

``` yaml
environment:
  RABBITMQ_DEFAULT_USER: test
```

Sets the default RabbitMQ username to `test` when RabbitMQ initializes a
new data directory.

``` yaml
  RABBITMQ_DEFAULT_PASS: ${RABBITMQ_DEFAULT_PASS:?Set RABBITMQ_DEFAULT_PASS in .env}
```

Sets the default RabbitMQ password from an environment variable.

The `:?` syntax is Compose variable validation: if
`RABBITMQ_DEFAULT_PASS` is unset or empty, Compose stops and displays
the supplied error message.

Example `.env` entry:

``` dotenv
RABBITMQ_DEFAULT_PASS=replace_with_a_strong_password
```

Do not commit the real `.env` file or real passwords to Git.

``` yaml
  RABBITMQ_DEFAULT_VHOST: /
```

Sets the default virtual host to `/`. A virtual host provides a logical
namespace for RabbitMQ exchanges, queues, and bindings.

``` yaml
secrets:
  - rabbitmq_password
```

Mounts the `rabbitmq_password` secret into this container, normally at:

``` text
/run/secrets/rabbitmq_password
```

**Important:** In the supplied file, the RabbitMQ password is configured
through `RABBITMQ_DEFAULT_PASS`, not read from
`/run/secrets/rabbitmq_password`. Therefore, this secret is mounted but
is not used by the shown RabbitMQ configuration. You should either
implement a supported secret-file approach for the selected RabbitMQ
image/version or remove this unused secret mount and definition. Do not
assume that declaring a secret automatically makes the application read
it.

``` yaml
volumes:
  - rabbitmq_data:/var/lib/rabbitmq
```

Persists RabbitMQ's data, including broker state, in the named volume
`rabbitmq_data`. The volume is declared later in the top-level `volumes`
section.

``` yaml
networks:
  - vprofile-network
```

Connects RabbitMQ to the shared application network.

``` yaml
healthcheck:
  test: ["CMD", "rabbitmq-diagnostics", "-q", "ping"]
```

Runs RabbitMQ's diagnostic ping command.

-   `CMD` executes the program directly, without asking a shell to
    interpret the command.
-   `rabbitmq-diagnostics ping` checks whether the RabbitMQ node
    responds.
-   `-q` requests quiet output.

``` yaml
  interval: 15s
  timeout: 10s
  retries: 5
  start_period: 40s
```

-   Checks every 15 seconds.
-   Allows 10 seconds for each check.
-   Marks the container unhealthy after five consecutive failures.
-   Gives RabbitMQ 40 seconds of startup grace.

``` yaml
security_opt:
  - no-new-privileges:true
```

Applies the no-new-privileges security setting to RabbitMQ.

------------------------------------------------------------------------

## 6. Tomcat application --- `app01`

``` yaml
app01:
```

Defines the Java application service. This is the application tier
between Nginx and the backend services.

``` yaml
image: harbor.lab.local/devops-senior/vapp:v4
```

Uses the `vapp:v4` image from a private Harbor registry.

-   `harbor.lab.local` is the registry hostname.
-   `devops-senior` is the image project or namespace.
-   `vapp` is the image name.
-   `v4` is the image tag.

The Docker host must be able to resolve and reach the Harbor registry.
If authentication is required, log in before pulling:

``` bash
docker login harbor.lab.local
```

Then pull the image:

``` bash
docker compose pull app01
```

``` yaml
container_name: vprofile-app
```

Assigns a fixed container name.

``` yaml
restart: unless-stopped
```

Restarts the application container after unexpected exits unless it was
explicitly stopped.

``` yaml
depends_on:
  db01:
    condition: service_healthy
  mc01:
    condition: service_healthy
  rmq01:
    condition: service_healthy
```

Controls startup ordering and readiness dependencies.

-   Compose starts the database, Memcached, and RabbitMQ before starting
    the application.
-   `condition: service_healthy` tells Compose to wait until each
    dependency's health check reports healthy.
-   This is stronger than merely waiting for a container to be running.

This helps avoid starting the application before its dependencies are
ready. It does not guarantee that the application will remain connected
forever; applications should still handle temporary database or broker
failures and reconnect when appropriate.

``` yaml
networks:
  - vprofile-network
```

Connects the application to the shared network so it can communicate
with MySQL, Memcached, RabbitMQ, and Nginx.

There is no `ports` entry for `app01`. This means its Tomcat port is not
published directly on the host. Nginx reaches it internally over
`vprofile-network`.

------------------------------------------------------------------------

## 7. Nginx reverse proxy --- `web01`

``` yaml
web01:
```

Defines the Nginx service. It is the entry point for clients connecting
to the application.

``` yaml
image: nginx:1.28-alpine
```

Uses Nginx 1.28 based on Alpine Linux.

``` yaml
container_name: vprofile-nginx
```

Sets a fixed container name.

``` yaml
restart: unless-stopped
```

Restarts Nginx after unexpected exits unless it was explicitly stopped.

``` yaml
ports:
  - "80:80"
```

Publishes a container port on the Docker host.

The format is:

``` text
HOST_PORT:CONTAINER_PORT
```

Therefore:

-   Host port `80` receives client traffic.
-   Container port `80` receives that traffic inside Nginx.

You can access the application using:

``` text
http://DOCKER_HOST_IP/
```

Because no host IP is specified, Docker normally publishes the port on
all host interfaces. Consider binding to a specific interface or
restricting access with a firewall if appropriate.

``` yaml
volumes:
  - ./nginx/default.conf:/etc/nginx/conf.d/default.conf:ro
```

Mounts the project's Nginx configuration file into the container.

-   `./nginx/default.conf` is the configuration file on the host.
-   `/etc/nginx/conf.d/default.conf` is where Nginx loads the server
    configuration.
-   `:ro` mounts it read-only.

The configuration should define how Nginx forwards incoming requests to
the application container. For example, the upstream target will
commonly use the Compose service name `app01` and the port on which
Tomcat listens. The exact target port must match the application image.

``` yaml
depends_on:
  app01:
    condition: service_started
```

Tells Compose to start `app01` before starting Nginx.

`service_started` means the application container has started; it does
**not** mean Tomcat is ready to serve requests. If the application image
has a meaningful health check, consider using
`condition: service_healthy` instead.

``` yaml
networks:
  - vprofile-network
```

Connects Nginx to the same network as the application. This allows Nginx
to resolve `app01` by its service name.

``` yaml
healthcheck:
  test: ["CMD", "nginx", "-t"]
```

Runs Nginx's configuration test.

-   `nginx -t` checks the configuration syntax and attempts to open
    referenced configuration files.
-   It is useful for detecting invalid configuration.
-   It does not prove that the application is reachable or that HTTP
    requests are being served successfully.

``` yaml
  interval: 30s
  timeout: 5s
  retries: 3
```

-   Runs the check every 30 seconds.
-   Allows five seconds for a check.
-   Marks Nginx unhealthy after three consecutive failures.

No `start_period` is specified, so Docker uses its default behavior.

``` yaml
security_opt:
  - no-new-privileges:true
```

Applies the no-new-privileges security setting to Nginx.

------------------------------------------------------------------------

## 8. Persistent Docker volumes

``` yaml
volumes:
```

Begins the top-level named-volume declarations. A named volume is
managed by Docker and can outlive the container that uses it.

``` yaml
mysql_data:
  name: ${DB_VOLUME_NAME}
```

Declares the Compose volume key `mysql_data` and gives the actual Docker
volume a name supplied by `${DB_VOLUME_NAME}`.

For example:

``` dotenv
DB_VOLUME_NAME=vprofile_mysql_data
```

The service refers to the Compose key `mysql_data`; Docker creates or
uses the actual volume name `vprofile_mysql_data`.

``` yaml
rabbitmq_data:
  name: vprofile_rabbitmq_data
```

Declares a named volume with the explicit Docker volume name
`vprofile_rabbitmq_data`.

**Why volumes matter:** Containers are replaceable. Database files
stored only in a container's writable layer can be lost when that
container is removed. Named volumes keep data separately.

Useful commands:

``` bash
# List Docker volumes
docker volume ls

# Inspect a volume
docker volume inspect vprofile_mysql_data

# See which volumes a Compose project uses
docker compose config
```

Be careful with:

``` bash
docker compose down -v
```

The `-v` option removes Compose-managed named volumes declared in the
Compose file. That can permanently delete the MySQL and RabbitMQ data
stored in those volumes.

------------------------------------------------------------------------

## 9. Private Docker bridge network

``` yaml
networks:
```

Begins the top-level network declarations.

``` yaml
vprofile-network:
  driver: bridge
```

Creates a user-defined Docker bridge network named for this Compose
network.

A user-defined bridge network provides:

-   Container-to-container communication.
-   Automatic DNS resolution using service names.
-   Isolation from containers that are not attached to this network.

All five services are attached to this network. Only Nginx publishes a
port to the host in this Compose file.

**Important distinction:** A bridge network is not automatically an
internet-isolated network. Containers can generally make outbound
connections through the host's networking unless additional restrictions
are configured. Also, services on this network can communicate with each
other; the network does not enforce application-level access controls.

------------------------------------------------------------------------

## 10. Docker secrets

``` yaml
secrets:
```

Begins the top-level secret definitions. These entries tell Compose
where the source files are located. A service must also list a secret
under its own `secrets` key to receive it.

``` yaml
mysql_root_password:
  file: ./secrets/mysql_root_password.txt
```

Defines a secret called `mysql_root_password` using a local file.

-   Source file: `./secrets/mysql_root_password.txt`
-   Mounted in `db01` because that service requests it.
-   Default in-container path: `/run/secrets/mysql_root_password`

The MySQL service uses this file through `MYSQL_ROOT_PASSWORD_FILE` and
its health check.

``` yaml
mysql_app_password:
  file: ./secrets/mysql_app_password.txt
```

Defines another secret using a local file. However, **the supplied
Compose file does not attach this secret to any service**. It is
therefore not mounted into a container by the shown configuration.

If the application needs a dedicated MySQL application-user password,
you must configure the database initialization and application to use
it, and attach the secret to the relevant service. Do not assume that
defining a top-level secret creates a MySQL user or automatically
configures the application.

``` yaml
rabbitmq_password:
  file: ./secrets/rabbitmq_password.txt
```

Defines a RabbitMQ password secret file. The `rmq01` service requests
this secret, so it is mounted inside that container. However, the
supplied environment configuration reads the password from
`${RABBITMQ_DEFAULT_PASS}` instead. The mounted file is not referenced
by the shown command or environment configuration.

Choose one deliberate password-management approach and configure it
consistently. Avoid keeping duplicate password sources that can drift
out of sync.

### Important secret-handling note

Local Compose file-backed secrets are useful for avoiding hard-coded
passwords in the YAML file, but they are not equivalent to a centralized
production secrets manager. Protect the source files with suitable host
filesystem permissions, do not commit them to Git, and understand the
limitations of local Compose secrets.

A suitable `.gitignore` entry might be:

``` gitignore
.env
secrets/*.txt
```

If you use example files, commit templates containing placeholders
rather than real credentials, for example:

``` text
secrets/mysql_root_password.txt.example
```

------------------------------------------------------------------------

## 11. How the services start

With the dependency conditions in this file, the intended startup
sequence is:

1.  Compose starts `db01`, `mc01`, and `rmq01`.
2.  Compose waits for their health checks to report healthy.
3.  Compose starts `app01`.
4.  Compose starts `web01` after `app01` has started.

The last step does not wait for Tomcat readiness because Nginx uses
`service_started`, not `service_healthy`.

The dependency conditions affect startup ordering. They do not provide a
complete runtime orchestration or automatic recovery strategy for every
application failure.

------------------------------------------------------------------------

## 12. Useful Docker Compose commands

Run these commands from the directory containing the Compose file.

``` bash
# Validate and render the Compose configuration after variable substitution
docker compose config

# Show the services defined in the Compose project
docker compose config --services

# Create and start the services in the background
docker compose up -d

# Build images if the Compose file defines build instructions, then start
docker compose up -d --build

# List containers and their current states
docker compose ps

# Include health status in the container listing
docker compose ps

# Follow logs from all services
docker compose logs -f

# Follow logs from one service
docker compose logs -f db01

# Show the last 100 log lines from a service
docker compose logs --tail=100 app01

# Restart one service
docker compose restart app01

# Stop and remove containers and the Compose network
# Named volumes are retained unless -v is supplied
docker compose down

# Stop and remove containers, network, and Compose-managed volumes
# WARNING: this can delete database data
docker compose down -v
```

To check health status directly:

``` bash
docker inspect --format='{{.Name}}: {{.State.Status}} / {{if .State.Health}}{{.State.Health.Status}}{{else}}no healthcheck{{end}}' \
  $(docker compose ps -q)
```

To inspect a specific service:

``` bash
docker compose exec db01 sh
docker compose exec app01 sh
docker compose exec web01 sh
```

Use `docker compose exec` only when the service is running.

------------------------------------------------------------------------

## 13. Important review points for this exact file

1.  **RabbitMQ password source:** `RABBITMQ_DEFAULT_PASS` reads from the
    environment, while `rabbitmq_password` is mounted as a secret but
    not used. Align these settings.
2.  **Unused MySQL application secret:** `mysql_app_password` is
    declared but not attached to any service. It does not create an
    application database user by itself.
3.  **MySQL initialization is first-run behavior:** `db_backup.sql` is
    normally imported only when MySQL initializes an empty data
    directory. Recreating the container while retaining `mysql_data`
    will not re-run the import.
4.  **Nginx readiness:** `nginx -t` validates configuration syntax; it
    does not test whether Tomcat is responding. Consider a real HTTP
    health check if you need to monitor end-to-end availability.
5.  **Application readiness:** `service_started` does not mean Tomcat is
    ready. Consider adding an application health check and changing
    Nginx's dependency to `service_healthy`.
6.  **No direct host ports for backend services:** MySQL, Memcached,
    RabbitMQ, and Tomcat are not published to the host. This reduces
    direct host exposure; Nginx is the only published entry point.
7.  **Environment file protection:** Keep real credentials out of Git.
    Commit a `.env.example` with placeholder values if you need to
    document required variables.
8.  **Image versioning:** Prefer tested, controlled image versions or
    digests. Review image updates before applying them to an important
    environment.
9.  **Container names:** Explicit `container_name` values are convenient
    but prevent scaling those services with multiple replicas through
    Compose.
10. **Backups:** Named volumes provide persistence, not backups. Back up
    the MySQL data and test restoration independently.

## 14. Example `.env.example`

This is a template only. Replace the example values in your private
`.env` file. Do not use these sample passwords in a real environment.

``` dotenv
MYSQL_IMAGE=mysql:8.0
DB_CONTAINER_NAME=vprofile-db
DB_VOLUME_NAME=vprofile_mysql_data
MYSQL_DATABASE=vprofile

# Use a strong, unique value in your private .env file
RABBITMQ_DEFAULT_PASS=replace_with_a_strong_unique_password
```

The `MYSQL_ROOT_PASSWORD` is not listed here because this Compose file
reads it from `./secrets/mysql_root_password.txt`.

## 15. Final concept to remember

Docker Compose describes the desired multi-container application:

-   **Images** define what software runs.
-   **Services** define how containers are configured and connected.
-   **Environment variables** pass configuration into containers.
-   **Secrets** provide selected containers with sensitive files.
-   **Volumes** preserve data beyond a container's lifetime.
-   **Networks** allow services to communicate.
-   **Health checks** report whether a service passes its configured
    readiness test.
-   **`depends_on`** controls startup ordering and, when configured with
    `service_healthy`, can wait for dependencies to become healthy.
-   **Port publishing** exposes a container port through the Docker
    host.

Understanding these sections makes it easier to troubleshoot startup
failures, connectivity problems, missing configuration, data
persistence, and security issues.
