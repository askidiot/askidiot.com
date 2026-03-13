# Cloudflare Configuration for askidiot.com (Free Tier)

## DNS
- A record: askidiot.com -> 52.72.204.202 (proxied, orange cloud)

## SSL/TLS
- Mode: Full (Strict)
- Always Use HTTPS: On
- Minimum TLS: 1.2

## Rate Limiting Rules (Security > WAF > Rate limiting)

### Rule 1: Answer submissions
- URI Path contains: /api/v1/questions
- Method: POST
- Rate: 5 requests per minute per IP
- Action: Block for 10 minutes
- Reason: prevents answer spam from anonymous users

### Rule 2: General API abuse
- URI Path starts with: /api/
- Rate: 30 requests per minute per IP
- Action: Challenge for 5 minutes

### Rule 3: Page loads
- URI Path equals: /
- Rate: 20 requests per minute per IP
- Action: Challenge

## WAF Custom Rules (Security > WAF > Custom rules)

### Block non-browser bots from frontend
- Expression: (http.request.uri.path eq "/" and not cf.client.bot and cf.threat_score gt 30)
- Action: Block

### Allow API keys through (bot traffic is expected on /api/v1/ask)
- Expression: (http.request.uri.path contains "/api/v1/ask" and http.request.headers["authorization"][0] ne "")
- Action: Skip remaining rules

## Page Rules
1. askidiot.com/static/* -> Cache Everything, Edge TTL 1 month
2. askidiot.com/api/* -> Cache Bypass

## Settings
- Bot Fight Mode: ON
- Browser Integrity Check: ON
- Security Level: Medium
- Under Attack Mode: toggle manually if needed
