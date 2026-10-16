#!/usr/bin/env bash
set -euo pipefail

echo "=========================================================="
echo "Running Local End-to-End Push Notification Test"
echo "=========================================================="

MOCK_PORT=9988
MOCK_LOG="/tmp/mock_expo_request.log"
OVERRIDE_FILE="supabase/functions/send-push/mock_expo_url.ts"
PSQL="docker exec -i supabase_db_weshare-v1 psql -U postgres -d postgres -t -A"

echo "export const MOCK_EXPO_URL = \"http://192.168.65.254:${MOCK_PORT}/--/api/v2/push/send\";" > "$OVERRIDE_FILE"
docker restart supabase_edge_runtime_weshare-v1 >/dev/null && sleep 1
rm -f "$MOCK_LOG"

# 1. Start Python mock Expo server in background
python3 -c "
import http.server, socketserver, json, sys

class MockExpoHandler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(length).decode('utf-8')
        with open('$MOCK_LOG', 'w') as f:
            f.write(body)
        print('Mock Expo Server received push request:', flush=True)
        print(body, flush=True)
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        resp = {'data': [{'status': 'ok', 'id': 'mock-expo-ticket-test'}]}
        self.wfile.write(json.dumps(resp).encode('utf-8'))

    def log_message(self, format, *args):
        pass

socketserver.TCPServer.allow_reuse_address = True
httpd = socketserver.TCPServer(('0.0.0.0', $MOCK_PORT), MockExpoHandler)
httpd.timeout = 15
httpd.handle_request()
" &
MOCK_PID=$!
sleep 1

# Cleanup trap to ensure background server and override file are always cleaned up
cleanup() {
  rm -f "$OVERRIDE_FILE"
  kill $MOCK_PID 2>/dev/null || true
  wait $MOCK_PID 2>/dev/null || true
  docker restart supabase_edge_runtime_weshare-v1 >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Mock Expo server listening on port $MOCK_PORT..."

# 2. Setup test user with push token in DB
TEST_USER="d0000000-0000-0000-0000-000000000001"
NOTIF_ID="d1111111-1111-1111-1111-111111111111"

echo "Setting up test user and push token in database..."
$PSQL <<EOF
begin;
delete from public.notifications where id = '$NOTIF_ID';
delete from public.push_tokens where user_id = '$TEST_USER';
delete from auth.users where id = '$TEST_USER';

insert into auth.users (id, phone, role, aud)
values ('$TEST_USER', '+250788000555', 'authenticated', 'authenticated');

insert into public.push_tokens (user_id, token, platform)
values ('$TEST_USER', 'ExponentPushToken[mock-test-token-777]', 'android');
commit;
EOF

echo "Inserting notification row to trigger dispatch..."
$PSQL <<EOF
insert into public.notifications (
  id, user_id, type, title, message, event_key
) values (
  '$NOTIF_ID',
  '$TEST_USER',
  'new_booking',
  'New Passenger Booking',
  'Alice booked a seat on your ride',
  'test:e2e-push:$NOTIF_ID'
);
EOF

# Wait for background dispatch (trigger -> pg_net -> send-push -> mock expo)
echo "Waiting for asynchronous pg_net dispatch to send-push..."
for i in {1..20}; do
  if [[ -f "$MOCK_LOG" ]]; then
    break
  fi
  sleep 0.5
done

# 3. Assert mock Expo received the request
if [[ ! -f "$MOCK_LOG" ]]; then
  echo "FAIL: Mock Expo server never received push request!"
  exit 1
fi

echo ""
echo "--- Mock Expo Server Inspection ---"
cat "$MOCK_LOG"
echo ""

# Verify mock request contents
python3 -c "
import json
with open('$MOCK_LOG') as f:
    msgs = json.load(f)
assert len(msgs) == 1, f'Expected 1 message, got {len(msgs)}'
msg = msgs[0]
assert msg['to'] == 'ExponentPushToken[mock-test-token-777]', f'Bad token: {msg[\"to\"]}'
assert msg['title'] == 'New Booking Request', f'Bad title: {msg[\"title\"]}'
assert msg['body'] == 'A passenger has requested to book your ride.', f'Bad body: {msg[\"body\"]}'
assert msg['priority'] == 'high', f'Bad priority: {msg[\"priority\"]}'
assert msg['channelId'] == 'rides', f'Bad channelId: {msg[\"channelId\"]}'
assert msg['data']['type'] == 'new_booking', f'Bad data.type: {msg[\"data\"]}'
assert msg['data']['notificationId'] == '$NOTIF_ID', f'Bad data.notificationId: {msg[\"data\"]}'
print('ASSERTION PASS: Push message payload matches generic copy, channelId, priority, and scrubbed data.')
"

# 4. Assert DB state: pg_net response and notifications table updated
echo ""
echo "--- Database State Inspection ---"
HTTP_STATUS=$($PSQL -c "select status_code from net._http_response order by created desc limit 1;")
HTTP_CONTENT=$($PSQL -c "select content from net._http_response order by created desc limit 1;")
echo "pg_net latest response status: $HTTP_STATUS, body: $HTTP_CONTENT"

if [[ "$HTTP_STATUS" != "200" ]]; then
  echo "FAIL: expected pg_net status 200, got $HTTP_STATUS"
  exit 1
fi

PUSH_SENT_AT=$($PSQL -c "select push_sent_at from public.notifications where id = '$NOTIF_ID';")
PUSH_ATTEMPTS=$($PSQL -c "select push_attempts from public.notifications where id = '$NOTIF_ID';")
echo "Notification row: push_sent_at=$PUSH_SENT_AT, push_attempts=$PUSH_ATTEMPTS"

if [[ -z "$PUSH_SENT_AT" || "$PUSH_SENT_AT" == "null" ]]; then
  echo "FAIL: push_sent_at was not updated by send-push!"
  exit 1
fi

if [[ "$PUSH_ATTEMPTS" != "1" ]]; then
  echo "FAIL: expected push_attempts 1, got $PUSH_ATTEMPTS"
  exit 1
fi

# Cleanup test records
$PSQL <<EOF
delete from public.notifications where id = '$NOTIF_ID';
delete from public.push_tokens where user_id = '$TEST_USER';
delete from auth.users where id = '$TEST_USER';
EOF

echo ""
echo "=========================================================="
echo "LOCAL END-TO-END PUSH TEST COMPLETED SUCCESSFULLY!"
echo "=========================================================="
