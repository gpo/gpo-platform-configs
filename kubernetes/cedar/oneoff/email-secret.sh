#!/bin/bash
# Saves what Cedar needs to send real email as a new version of the cedar-email
# secret in production's Google Secret Manager. Asks for the key and the signing
# secret without showing them, and leaves no copy behind.
set -euo pipefail

refuse() { echo "$1 Nothing was changed." >&2; exit 1; }

read -r -p 'Sender, as "Name <address@gpo.ca>": ' EMAIL_FROM
IFS= read -r -s -p 'Resend API key: ' RESEND_API_KEY; echo
IFS= read -r -s -p 'Webhook signing secret: ' RESEND_WEBHOOK_SECRET; echo

sender='^[^<>@"]+ <[^[:space:]<>@]+@gpo\.ca>$'
[[ "${EMAIL_FROM}" =~ ${sender} ]] || refuse 'The sender is not in the form "Name <address@gpo.ca>".'
[[ "${RESEND_API_KEY}" =~ ^re_[A-Za-z0-9_]+$ ]] || refuse 'The API key does not look like "re_" and letters or digits.'
[[ "${RESEND_WEBHOOK_SECRET}" =~ ^whsec_[A-Za-z0-9+/=]+$ ]] || refuse 'The signing secret does not look like "whsec_" and letters or digits.'

# Through the environment, so that neither secret is ever a command's argument.
export EMAIL_FROM RESEND_API_KEY RESEND_WEBHOOK_SECRET
jq --null-input 'env | {EMAIL_FROM, RESEND_API_KEY, RESEND_WEBHOOK_SECRET}' \
  | gcloud secrets versions add cedar-email --project=gpo-eng-prod --data-file=-
