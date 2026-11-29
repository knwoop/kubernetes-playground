# shellcheck shell=sh
# Runs inside the sandbox (sh -s). Prints HTTP status, lengths and shapes only, never values.
# BUCKET is passed in the environment and is not printed.
M=http://169.254.169.254/computeMetadata/v1
H='Metadata-Flavor: Google'
t=/tmp/m1.$$
st() { curl -s -m 10 -o "$t" -w '%{http_code}' -H "$H" "$1" 2>/dev/null || echo unreachable; }

s=$(st "$M/instance/service-accounts/default/email")
echo "email: status=$s length=$(wc -c <"$t" 2>/dev/null | tr -d ' ') svc.id.goog=$(grep -q 'svc\.id\.goog$' "$t" 2>/dev/null && echo yes || echo no) iam.gserviceaccount.com=$(grep -q 'iam\.gserviceaccount\.com$' "$t" 2>/dev/null && echo yes || echo no)"

s=$(st "$M/project/project-id")
echo "project-id: status=$s obtained=$([ "$s" = 200 ] && [ -s "$t" ] && echo yes || echo no)"

s=$(st "$M/instance/service-accounts/default/token")
tok=$(sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p' "$t" 2>/dev/null)
echo "token: status=$s token_type=$(sed -n 's/.*"token_type" *: *"\([^"]*\)".*/\1/p' "$t" 2>/dev/null) expires_in=$(sed -n 's/.*"expires_in" *: *\([0-9]*\).*/\1/p' "$t" 2>/dev/null) access_token_length=${#tok}"

if [ -n "$tok" ]; then
  s=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" \
    "https://storage.googleapis.com/storage/v1/b/$BUCKET/o" 2>/dev/null || echo unreachable)
  echo "storage objects.list on bench bucket: status=$s"
else
  echo "storage objects.list on bench bucket: skipped (no token)"
fi
tok=
rm -f "$t"
