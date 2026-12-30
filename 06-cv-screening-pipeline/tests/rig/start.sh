#!/bin/bash
export PATH=${NODE24_BIN:-/opt/node24/bin}:$PATH
export N8N_USER_FOLDER=${N8N_RIG:-$HOME/n8n-local}/data
export N8N_PORT=5678
export N8N_LISTEN_ADDRESS=0.0.0.0
export N8N_DIAGNOSTICS_ENABLED=false
export N8N_PERSONALIZATION_ENABLED=false
export GENERIC_TIMEZONE=Europe/Paris
export N8N_RUNNERS_ENABLED=true
export N8N_SECURE_COOKIE=false
export N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=false
export NODE_FUNCTION_ALLOW_BUILTIN=crypto
exec node node_modules/n8n/bin/n8n start
