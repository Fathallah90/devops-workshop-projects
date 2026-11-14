#!/usr/bin/env bash
set -Eeuo pipefail

SECRET_FILE="/run/secrets/rabbitmq_password"
CONFIG_DIR="/run/rabbitmq-config"
CONFIG_FILE="${CONFIG_DIR}/rabbitmq.conf"

if [[ ! -s "$SECRET_FILE" ]]; then
	echo "ERROR: RabbitMQ password secret is missing or empty."
	exit 1
fi

password="$(<"$SECRET_FILE")"

if [[ ! "$password" =~ ^[[:alnum:]]+$ ]]; then
	echo "ERROR: Password must contain only alphanumeric characters."
	exit 1
fi

umask 027

{
	printf 'default_user = test\n'
	printf 'default_pass = "%s"\n' "$password"
	printf 'default_vhost = /\n'
} >"$CONFIG_FILE"

chmod 640 "$CONFIG_FILE"

export RABBITMQ_CONFIG_FILE="$CONFIG_FILE"

exec /usr/local/bin/docker-entrypoint.sh "$@"
