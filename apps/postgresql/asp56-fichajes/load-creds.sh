#!/bin/sh
# Fichajes de ejemplo (ASP-56), paso 0 de la carga: las credenciales de
# attendance_app. initContainer `creds` (kubectl) del Job asp56-fichajes-carga.
#
# Lee el Secret attendance-db-app de rrhh-system (lo crea el Job de usuarios de
# attendance, ASP-4) y deja username y password en $CREDS_DIR, un emptyDir en
# memoria que solo vive lo que el pod. No imprime la contraseña ni la pasa como
# argumento. El ServiceAccount solo puede leer ese Secret (load-rbac.yaml).
set -eu

: "${SECRETS_NS:=rrhh-system}" "${CREDS_DIR:=/creds}"
name=attendance-db-app
umask 077

kubectl -n "$SECRETS_NS" get secret "$name" -o jsonpath='{.data.username}' | base64 -d > "$CREDS_DIR/username"
kubectl -n "$SECRETS_NS" get secret "$name" -o jsonpath='{.data.password}' | base64 -d > "$CREDS_DIR/password"
[ "$(cat "$CREDS_DIR/username")" = attendance_app ] ||
  { echo "ERROR: $name tiene username '$(cat "$CREDS_DIR/username")', esperaba attendance_app" >&2; exit 1; }
grep -Eq '^[A-Za-z0-9]{32,}$' "$CREDS_DIR/password" ||
  { echo "ERROR: la contraseña de $name no tiene el formato esperado (32+ letras y números)" >&2; exit 1; }
echo "  $SECRETS_NS/$name: credenciales de attendance_app en memoria"
